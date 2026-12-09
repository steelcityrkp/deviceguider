#Requires -Version 7.2
<#
    DeviceGuider.Device
    The device manifest: which applications, tools and settings a device should have. Desired state
    comes from roles in config/devices.json (every device has 'base'; device.json chooses more, such
    as 'dev') plus the 'device' section of each workspace definition in this device's registry.

    - dg-device -WhatIf   what is present and what would be installed (read-only)
    - dg-device           installs what is missing; never removes anything
    - dg-device -Upgrade  also upgrades manifest items with a newer version (winget, npm)
    - dg-device -Export f writes the winget items as a WinGet Configuration file
    - dg-device-roles     chooses this device's roles (device.json)

    Item kinds: winget (packages, including Store ones), psmodule (PowerShell Gallery, current user),
    npm (global packages), dotnettool (.NET global tools), command (a program on PATH, with an
    optional install command from the configuration), windows (named Windows settings), git (global
    git settings), onedrive (where a OneDrive account's folder is: 'personal', or 'business' with
    its tenantId; for business accounts DeviceGuider sets the OneDrive policy DefaultRootDir before
    the account signs in, for the personal account it can only check). An item may add 'roles' (only on devices with one of them) and 'detect', a PowerShell test that finds it when its own probe cannot
    (an app installed outside winget). Any item can be check-only ("install": false) with a "remedy" to show instead.
    devices.json may also hold a 'drop' list: things never to (re)install. Nothing is removed automatically.
    And a 'windowsLifecycle' list: rows for dg-health's table of Windows end-of-updates dates.
#>
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Core\DeviceGuider.Core.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Workspaces\DeviceGuider.Workspaces.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Context\DeviceGuider.Context.psm1')

$script:DGDeviceKinds = 'winget', 'psmodule', 'npm', 'dotnettool', 'command', 'windows', 'git', 'onedrive'
# The OneDrive policy that sets where a work or school account's folder is created (value name: tenant id).
$script:DGOneDriveRootPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\OneDrive\DefaultRootDir'
$script:DGGuid = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
# Windows settings DeviceGuider knows how to read and set. Admin = needs an elevated process.
$script:DGWindowsSettings = @{
    longPaths       = @{ Name = 'Long paths'; Admin = $true; Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'; Value = 'LongPathsEnabled' }
    developerMode   = @{ Name = 'Developer mode'; Admin = $true; Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock'; Value = 'AllowDevelopmentWithoutDevLicense' }
    executionPolicy = @{ Name = 'Execution policy (current user)'; Admin = $false }
    # Check-only: the profile folder is named when the account is first created (Windows setup).
    profileFolderName = @{ Name = 'User profile folder name'; Admin = $false; CheckOnly = $true }
}

#region Desired state

function Get-DGDeviceManifestPath { [CmdletBinding()] param() Join-Path (Get-DGConfigRoot) 'devices.json' }

function ConvertTo-DGDeviceItem {
    <# Validates one manifest item and normalizes it. $Origin: 'role:<name>' or 'ws:<id>'. #>
    param($Raw, [string]$Origin, [string]$What, [string]$DefaultTenantId)
    $p = { param($n) Get-DGDefinitionProp $Raw $n }
    $kind = [string](& $p 'kind'); $id = [string](& $p 'id')
    if ($kind -notin $script:DGDeviceKinds) { throw "${What}: item kind '$kind' is not one of $($script:DGDeviceKinds -join ', ')." }
    if (-not $id) { throw "${What}: every item needs an 'id' ($kind)." }
    $known = 'kind', 'id', 'name', 'install', 'remedy', 'description', 'source', 'scope', 'override', 'minimumVersion', 'installCommand', 'value', 'detect', 'roles', 'folder', 'tenantId'
    foreach ($k in @($Raw.PSObject.Properties | ForEach-Object { $_.Name })) { if ($k -notin $known) { throw "${What}: item '$id' has an unknown field '$k'." } }
    $install = & $p 'install'; $install = if ($null -eq $install) { $true } else { [bool]$install }
    $item = [ordered]@{
        Origin = $Origin; Kind = $kind; Id = $id; Name = $(if (& $p 'name') { [string](& $p 'name') } else { $id })
        Install = $install; Remedy = [string](& $p 'remedy'); Source = ''; Scope = ''; Override = ''; MinimumVersion = ''; InstallCommand = ''; Value = $null; Folder = ''; TenantId = ''; Detect = [string](& $p 'detect'); Roles = @(& $p 'roles' | Where-Object { $_ } | ForEach-Object { [string]$_ })
    }
    switch ($kind) {
        'winget' {
            $item.Source = if (& $p 'source') { [string](& $p 'source') } else { 'winget' }
            if ($item.Source -notin 'winget', 'msstore') { throw "${What}: winget item '$id': source must be winget or msstore." }
            $item.Scope = [string](& $p 'scope')
            if ($item.Scope -and $item.Scope -notin 'user', 'machine') { throw "${What}: winget item '$id': scope must be user or machine." }
            $item.Override = [string](& $p 'override')
        }
        'psmodule' { $item.MinimumVersion = [string](& $p 'minimumVersion') }
        'command' {
            $item.InstallCommand = [string](& $p 'installCommand')
            if (-not $item.InstallCommand) { $item.Install = $false }
        }
        'windows' {
            if (-not $script:DGWindowsSettings.ContainsKey($id)) { throw "${What}: Windows setting '$id' is not one of $($script:DGWindowsSettings.Keys -join ', ')." }
            $item.Value = & $p 'value'
            if ($null -eq $item.Value) { throw "${What}: Windows setting '$id' needs a 'value'." }
            if ($id -eq 'executionPolicy' -and [string]$item.Value -notin 'RemoteSigned', 'AllSigned', 'Unrestricted', 'Bypass', 'Restricted') { throw "${What}: executionPolicy value '$($item.Value)' is invalid." }
            if ($id -eq 'profileFolderName') {
                if ($item.Value -isnot [string] -or $item.Value -notmatch '^[^\\/:*?"<>|.][^\\/:*?"<>|]{0,63}$') { throw "${What}: profileFolderName needs a folder name." }
                $item.Install = $false
                if (-not $item.Remedy) { $item.Remedy = "Named when Windows is installed: put an answer file on the install USB with tools\New-SetupAnswerFile.ps1 -UserName $($item.Value). An existing profile folder can't be renamed safely." }
            }
            elseif ($id -ne 'executionPolicy' -and $item.Value -isnot [bool]) { throw "${What}: Windows setting '$id' needs true or false." }
            $item.Name = if (& $p 'name') { [string](& $p 'name') } else { $script:DGWindowsSettings[$id].Name }
        }
        'onedrive' {
            if ($id -notin 'personal', 'business') { throw "${What}: onedrive item id must be 'personal' or 'business'." }
            $item.Folder = [string](& $p 'folder')
            if (-not $item.Folder -or -not [System.IO.Path]::IsPathRooted($item.Folder) -or -not (Split-Path -Parent $item.Folder)) { throw "${What}: onedrive item '$id' needs the full path of its OneDrive folder in 'folder'." }
            $item.Folder = $item.Folder.TrimEnd('\', '/')
            $item.TenantId = [string](& $p 'tenantId')
            # In a workspace definition, a work account defaults to the workspace's Azure tenant.
            if ($id -eq 'business' -and -not $item.TenantId) { $item.TenantId = $DefaultTenantId }
            if ($id -eq 'business' -and $item.TenantId -notmatch $script:DGGuid) { throw "${What}: onedrive business item needs the organization's 'tenantId' (a GUID), or azure.tenantId in its workspace definition." }
            if ($id -eq 'personal' -and $item.TenantId) { throw "${What}: onedrive personal item takes no tenantId." }
            # The personal account has no location policy: check-only.
            if ($id -eq 'personal') { $item.Install = $false }
            if (-not (& $p 'name')) { $item.Name = "OneDrive $id folder" }
        }
        'git' {
            if ($id -notmatch '^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z0-9-]+)+$') { throw "${What}: git setting '$id' is not a git config key." }
            $item.Value = [string](& $p 'value')
            if ($item.Value -eq '') { throw "${What}: git setting '$id' needs a 'value'." }
        }
    }
    foreach ($r in $item.Roles) { if ($r -notmatch '^[a-z][a-z0-9-]*$') { throw "${What}: item '$id': role '$r' must be lowercase letters, digits and '-'." } }
    if (-not $item.Install -and -not $item.Remedy) { $item.Remedy = 'Install it by hand (check-only item).' }
    [pscustomobject]$item
}

function Get-DGDeviceManifest {
    <# Roles from config/devices.json: name -> { Description, Items }. 'base' always exists (may be empty). #>
    [CmdletBinding()] param()
    $roles = [ordered]@{ base = [pscustomobject]@{ Description = ''; Items = @() } }
    $path = Get-DGDeviceManifestPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $roles }
    $what = 'Device manifest (devices.json)'
    $j = Read-DGJson -Path $path -Description $what
    if ((Get-DGDefinitionProp $j 'schemaVersion') -ne 1) { throw "${what}: unsupported or missing schemaVersion (expected 1)." }
    foreach ($k in @($j.PSObject.Properties | ForEach-Object { $_.Name })) { if ($k -notin 'schemaVersion', 'description', 'roles', 'drop', 'windowsLifecycle') { throw "${what}: unknown field '$k'." } }
    $r = Get-DGDefinitionProp $j 'roles'
    foreach ($role in @(if ($r) { $r.PSObject.Properties })) {
        if ($role.Name -notmatch '^[a-z][a-z0-9-]*$') { throw "${what}: role name '$($role.Name)' must be lowercase letters, digits and '-'." }
        $items = @(foreach ($i in @(Get-DGDefinitionProp $role.Value 'items' | Where-Object { $null -ne $_ })) { ConvertTo-DGDeviceItem $i "role:$($role.Name)" "$what, role '$($role.Name)'" })
        $roles[$role.Name] = [pscustomobject]@{ Description = [string](Get-DGDefinitionProp $role.Value 'description'); Items = $items }
    }
    return $roles
}

function Get-DGDeviceDrop {
    <#
        The 'drop' list in config/devices.json: things I decided not to keep. "Drop" means never
        (re)install; nothing is removed automatically. Each entry: name (required); kind + id (a
        manifest item that dg-device then never plans); match (wildcards for startup program names,
        reported by dg-health); reason.
    #>
    [CmdletBinding()] param()
    $path = Get-DGDeviceManifestPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
    $what = 'Device manifest (devices.json), drop'
    $j = Read-DGJson -Path $path -Description 'Device manifest (devices.json)'
    foreach ($raw in @(Get-DGDefinitionProp $j 'drop' | Where-Object { $null -ne $_ })) {
        $p = { param($n) Get-DGDefinitionProp $raw $n }
        foreach ($k in @($raw.PSObject.Properties | ForEach-Object { $_.Name })) { if ($k -notin 'name', 'kind', 'id', 'match', 'reason') { throw "${what}: unknown field '$k'." } }
        $name = [string](& $p 'name')
        if (-not $name) { throw "${what}: every entry needs a 'name'." }
        $kind = [string](& $p 'kind'); $id = [string](& $p 'id')
        if (($kind -and -not $id) -or ($id -and -not $kind)) { throw "${what}: '$name' needs both 'kind' and 'id', or neither." }
        if ($kind -and $kind -notin $script:DGDeviceKinds) { throw "${what}: '$name': kind '$kind' is not one of $($script:DGDeviceKinds -join ', ')." }
        $match = @(& $p 'match' | Where-Object { $_ } | ForEach-Object { [string]$_ })
        if (-not $id -and -not $match) { throw "${what}: '$name' needs 'kind' and 'id', or 'match', or both." }
        [pscustomobject]@{ Name = $name; Kind = $kind; Id = $id; Match = $match; Reason = [string](& $p 'reason') }
    }
}

function Get-DGDeviceWindowsLifecycle {
    <#
        The 'windowsLifecycle' list in config/devices.json: rows that add to or correct the engine's
        table of when each Windows version stops getting updates (read by dg-health). Each row:
        product ('Windows 10' or 'Windows 11'), version (e.g. 25H2), homePro and/or enterprise
        (yyyy-MM-dd), estimated (true when not yet on Microsoft's lifecycle page).
    #>
    [CmdletBinding()] param()
    $path = Get-DGDeviceManifestPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
    $what = 'Device manifest (devices.json), windowsLifecycle'
    $j = Read-DGJson -Path $path -Description 'Device manifest (devices.json)'
    $date = {
        param($v, $field, $label)
        if ($null -eq $v -or "$v" -eq '') { return $null }
        if ($v -is [datetime]) { return $v.Date }
        $d = [datetime]::MinValue
        if (-not [datetime]::TryParseExact([string]$v, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d)) { throw "${what}: '$label' ${field} must be a date (yyyy-MM-dd)." }
        $d
    }
    foreach ($raw in @(Get-DGDefinitionProp $j 'windowsLifecycle' | Where-Object { $null -ne $_ })) {
        $p = { param($n) Get-DGDefinitionProp $raw $n }
        foreach ($k in @($raw.PSObject.Properties | ForEach-Object { $_.Name })) { if ($k -notin 'product', 'version', 'homePro', 'enterprise', 'estimated') { throw "${what}: unknown field '$k'." } }
        $product = [string](& $p 'product'); $version = [string](& $p 'version')
        if ($product -notin 'Windows 10', 'Windows 11') { throw "${what}: product must be 'Windows 10' or 'Windows 11' (got '$product')." }
        if ($version -notmatch '^\d{2}H[12]$') { throw "${what}: version must look like 25H2 (got '$version')." }
        $label = "$product $version"
        $hp = & $date (& $p 'homePro') 'homePro' $label
        $ent = & $date (& $p 'enterprise') 'enterprise' $label
        if (-not $hp -and -not $ent) { throw "${what}: '$label' needs homePro or enterprise." }
        [pscustomobject]@{ Product = $product; Version = $version.ToUpperInvariant(); HomePro = $hp; Enterprise = $ent; Estimated = [bool](& $p 'estimated') }
    }
}

function Get-DGDeviceRole {
    <# This device's roles: 'base' plus device.json 'roles'. Chosen = whether roles were ever chosen here. #>
    [CmdletBinding()] param()
    $chosen = $null; try { $chosen = Get-DGDeviceSetting -Name 'roles' } catch { }
    [pscustomobject]@{ Roles = @(@('base') + @($chosen | Where-Object { $_ -and $_ -ne 'base' }) | Select-Object -Unique); Chosen = $null -ne $chosen }
}

function Set-DGDeviceRole {
    <# dg-device-roles <role>[,<role>]: records this device's roles in device.json ('base' is implied). #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Mandatory, Position = 0)][string[]]$Role)
    $known = (Get-DGDeviceManifest).Keys
    $roles = @($Role | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
    foreach ($r in $roles) { if ($r -notin $known) { throw "Role '$r' is not in devices.json (roles: $($known -join ', '))." } }
    $path = Get-DGDevicePath
    $device = Read-DGJson -Path $path -Description 'Device profile'
    $device | Add-Member -NotePropertyName roles -NotePropertyValue ([string[]]@($roles | Where-Object { $_ -ne 'base' })) -Force
    if ($PSCmdlet.ShouldProcess($path, "Set device roles: base$(if ($roles -ne 'base') { ', ' + (($roles | Where-Object { $_ -ne 'base' }) -join ', ') })")) { Write-DGJson -Path $path -InputObject $device }
}

function Get-DGWorkspaceDeviceItem {
    <# Items from the 'device' section of every workspace definition, in workspace order. #>
    [CmdletBinding()] param()
    foreach ($d in @(Get-DGWorkspaceDefinition | Where-Object Device | Sort-Object Workspace)) {
        $tenant = if ($d.Azure) { [string]$d.Azure.TenantId } else { '' }
        foreach ($raw in $d.Device.Items) { ConvertTo-DGDeviceItem $raw "ws:$($d.Workspace)" "Workspace definition '$($d.Workspace).json', device" $tenant }
    }
}

function Test-DGDeviceManifest {
    <# Validates devices.json and every workspace's device section (Install.ps1 runs this before installing). #>
    [CmdletBinding()] param()
    $null = Get-DGDeviceManifest
    $null = @(Get-DGDeviceDrop)
    $null = @(Get-DGDeviceWindowsLifecycle)
    $null = @(Get-DGWorkspaceDeviceItem)
}

function Get-DGDeviceItem {
    <#
        Everything this device should have, in order: its roles ('base' first), then each workspace in
        the registry that has a 'device' section. An item wanted twice is listed once (first origin,
        others in AlsoFrom).
    #>
    [CmdletBinding()] param()
    $manifest = Get-DGDeviceManifest
    $roles = (Get-DGDeviceRole).Roles
    foreach ($r in $roles) { if (-not $manifest.Contains($r)) { throw "This device's role '$r' (device.json) is not in devices.json." } }
    $all = [System.Collections.Generic.List[object]]::new()
    foreach ($r in $roles) { foreach ($i in $manifest[$r].Items) { $all.Add($i) } }
    foreach ($i in Get-DGWorkspaceDeviceItem) { $all.Add($i) }
    # An item with 'roles' applies only to devices with at least one of them.
    $all = @($all | Where-Object { -not $_.Roles.Count -or @($_.Roles | Where-Object { $_ -in $roles }).Count })
    # Dropped items are never planned, so never (re)installed or upgraded.
    $dropped = @{}
    foreach ($d in @(Get-DGDeviceDrop | Where-Object Id)) { $dropped["$($d.Kind):$($d.Id)".ToLowerInvariant()] = $d.Name }
    $all = @($all | Where-Object { -not $dropped.ContainsKey("$($_.Kind):$($_.Id)".ToLowerInvariant()) })
    $seen = @{}
    foreach ($i in $all) {
        $key = "$($i.Kind):$($i.Id)$(if ($i.TenantId) { ":$($i.TenantId)" })".ToLowerInvariant()
        if ($seen.ContainsKey($key)) { $seen[$key].AlsoFrom += $i.Origin; continue }
        $copy = $i.PSObject.Copy(); $copy | Add-Member -NotePropertyName AlsoFrom -NotePropertyValue @() -Force
        $seen[$key] = $copy
        $copy
    }
}

#endregion

#region Probes (each separate, so tests can replace them)

function Invoke-DGDeviceTool {
    <# Runs a program; returns Found, ExitCode, Output. Never throws for tool failures. #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Name, [string[]]$Arguments = @())
    $cmd = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { return [pscustomobject]@{ Found = $false; ExitCode = $null; Output = '' } }
    $saved = Get-DGLastExitCode
    try { $out = & $cmd.Source @Arguments 2>&1 | Out-String; $code = Get-DGLastExitCode }
    finally { Set-DGLastExitCode $saved }
    [pscustomobject]@{ Found = $true; ExitCode = $code; Output = [string]$out }
}

function Get-DGWingetInstalled {
    <# Ids of installed packages that winget can match to a source ('winget export'); $null if winget is missing. #>
    [CmdletBinding()] param()
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) "dg-winget-$PID-$([guid]::NewGuid().ToString('N').Substring(0, 6)).json"
    try {
        $t = Invoke-DGDeviceTool -Name 'winget' -Arguments @('export', '-o', $tmp, '--accept-source-agreements', '--disable-interactivity')
        if (-not $t.Found) { return $null }
        $ids = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        if (Test-Path -LiteralPath $tmp) {
            $j = Get-Content -LiteralPath $tmp -Raw -Encoding utf8 | ConvertFrom-Json
            foreach ($s in @($j.Sources)) { foreach ($p in @($s.Packages)) { [void]$ids.Add([string]$p.PackageIdentifier) } }
        }
        return , $ids
    }
    finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue -WhatIf:$false }
}

function Test-DGWingetPackage {
    <# Fallback for packages 'winget export' cannot match: asks winget directly. #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Id, [string]$Source = 'winget')
    $t = Invoke-DGDeviceTool -Name 'winget' -Arguments @('list', '--id', $Id, '--exact', '--source', $Source, '--accept-source-agreements', '--disable-interactivity')
    return ($t.Found -and $t.ExitCode -eq 0 -and $t.Output -match [regex]::Escape($Id))
}

function Test-DGPSModule {
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Name, [string]$MinimumVersion)
    $m = @(Get-Module -ListAvailable -Name $Name -ErrorAction SilentlyContinue)
    if ($MinimumVersion) { $m = @($m | Where-Object { $_.Version -ge [version]$MinimumVersion }) }
    return [bool]$m
}

function Get-DGNpmGlobal {
    <# Global npm package names; $null if npm is missing. #>
    [CmdletBinding()] param()
    $t = Invoke-DGDeviceTool -Name 'npm' -Arguments @('ls', '-g', '--depth=0', '--json')
    if (-not $t.Found) { return $null }
    $j = $null; try { $j = $t.Output | ConvertFrom-Json } catch { }
    $deps = Get-DGDefinitionProp $j 'dependencies'
    return , @(if ($deps) { $deps.PSObject.Properties.Name })
}

function Get-DGDotnetTool {
    <# .NET global tool package ids (lowercase); $null if dotnet is missing. #>
    [CmdletBinding()] param()
    $t = Invoke-DGDeviceTool -Name 'dotnet' -Arguments @('tool', 'list', '-g')
    if (-not $t.Found) { return $null }
    return , @(($t.Output -split "`r?`n") | Select-Object -Skip 2 | ForEach-Object { ($_ -split '\s+')[0] } | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() })
}

function Test-DGCommand {
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Name)
    return [bool](Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue)
}

function Get-DGOneDriveAccount {
    <# OneDrive accounts set up for this Windows user: Kind (personal, business), TenantId and Folder. #>
    [CmdletBinding()] param()
    foreach ($k in @(Get-ChildItem -LiteralPath 'HKCU:\Software\Microsoft\OneDrive\Accounts' -ErrorAction SilentlyContinue)) {
        $kind = if ($k.PSChildName -eq 'Personal') { 'personal' } elseif ($k.PSChildName -like 'Business*') { 'business' } else { '' }
        if (-not $kind) { continue }
        $v = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
        $folder = if ($v -and $null -ne $v.PSObject.Properties['UserFolder']) { [string]$v.UserFolder } else { '' }
        if (-not $folder) { continue }
        $tenant = if ($null -ne $v.PSObject.Properties['ConfiguredTenantId']) { [string]$v.ConfiguredTenantId } else { '' }
        [pscustomobject]@{ Kind = $kind; TenantId = $tenant; Folder = $folder.TrimEnd('\') }
    }
}

function Get-DGOneDriveRootPolicy {
    <# The DefaultRootDir policy value for a tenant (the folder its OneDrive folder is created in), or $null. #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$TenantId)
    $v = Get-ItemProperty -LiteralPath $script:DGOneDriveRootPolicy -Name $TenantId -ErrorAction SilentlyContinue
    if ($v) { return ([string]$v.$TenantId).TrimEnd('\') }
    return $null
}

function Get-DGOneDrivePolicyCommand([object]$Item) {
    <# The PowerShell line that sets an item's DefaultRootDir policy (run elevated). #>
    $parent = (Split-Path -Parent $Item.Folder) -replace "'", "''"
    "if (-not (Test-Path '$script:DGOneDriveRootPolicy')) { New-Item -Path '$script:DGOneDriveRootPolicy' -Force | Out-Null }; New-ItemProperty -LiteralPath '$script:DGOneDriveRootPolicy' -Name '$($Item.TenantId)' -PropertyType String -Value '$parent' -Force | Out-Null"
}

function Get-DGWindowsSettingValue {
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Id)
    if ($Id -eq 'executionPolicy') { return [string](Get-ExecutionPolicy -Scope CurrentUser) }
    if ($Id -eq 'profileFolderName') { return (Split-Path -Leaf ([Environment]::GetFolderPath('UserProfile'))) }
    $s = $script:DGWindowsSettings[$Id]
    $v = Get-ItemProperty -LiteralPath $s.Path -Name $s.Value -ErrorAction SilentlyContinue
    return ($v -and [int]$v.($s.Value) -eq 1)
}

function Get-DGGitGlobal {
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Key)
    $t = Invoke-DGDeviceTool -Name 'git' -Arguments @('config', '--global', '--get', $Key)
    if (-not $t.Found) { return $null }
    return $t.Output.Trim()
}

function Test-DGDetect {
    <# An item's 'detect' expression from the configuration: present when it returns something true. #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Expression)
    try { return [bool](& ([scriptblock]::Create($Expression)) 2>$null) } catch { return $false }
}

function ConvertFrom-DGWingetTable {
    <# Ids from a winget table (upgrade/list output): columns are found from the header line. #>
    param([string]$Text)
    $lines = @($Text -split "`r?`n" | ForEach-Object { ($_ -split "`r")[-1] })
    $h = -1
    for ($n = 0; $n -lt $lines.Count; $n++) { if ($lines[$n] -match '^Name\s+Id\s+Version\s+') { $h = $n; break } }
    if ($h -lt 0) { return @() }
    $idAt = $lines[$h].IndexOf('Id'); $verAt = $lines[$h].IndexOf('Version')
    foreach ($l in $lines[($h + 1)..($lines.Count - 1)]) {
        if ($l -match '^-+$' -or $l.Length -le $verAt) { continue }
        $id = $l.Substring($idAt, $verAt - $idAt).Trim()
        if ($id -and $id -notmatch '\s') { $id }
    }
}

function Get-DGWingetUpgradable {
    <# Ids of installed packages with a newer version available ('winget upgrade'); $null if winget is missing. #>
    [CmdletBinding()] param()
    $t = Invoke-DGDeviceTool -Name 'winget' -Arguments @('upgrade', '--accept-source-agreements', '--disable-interactivity')
    if (-not $t.Found) { return $null }
    $ids = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($i in ConvertFrom-DGWingetTable $t.Output) { [void]$ids.Add($i) }
    return , $ids
}

function Get-DGNpmOutdated {
    <# Global npm packages with a newer version; $null if npm is missing. #>
    [CmdletBinding()] param()
    $t = Invoke-DGDeviceTool -Name 'npm' -Arguments @('outdated', '-g', '--json')
    if (-not $t.Found) { return $null }
    $j = $null; try { $j = $t.Output | ConvertFrom-Json } catch { }
    return , @(if ($j) { $j.PSObject.Properties.Name })
}

function Get-DGPSModuleOutdated {
    <# Of these PowerShell modules, the ones with a newer stable version in the gallery than any installed; $null if no gallery command. #>
    [CmdletBinding()] param([string[]]$Name)
    $psrg = [bool](Get-Command Find-PSResource -ErrorAction SilentlyContinue)
    if (-not $psrg -and -not (Get-Command Find-Module -ErrorAction SilentlyContinue)) { return $null }
    $out = foreach ($n in @($Name | Where-Object { $_ })) {
        $have = @(Get-Module -ListAvailable -Name $n -ErrorAction SilentlyContinue | Sort-Object Version -Descending)[0]
        if (-not $have) { continue }
        $latest = $null
        try { $latest = if ($psrg) { (Find-PSResource -Name $n -ErrorAction Stop | Select-Object -First 1).Version } else { (Find-Module -Name $n -ErrorAction Stop).Version } } catch { continue }
        if ($latest -and [version]("$latest" -replace '[-+].*$', '') -gt $have.Version) { $n }
    }
    return , @($out)
}

function Get-DGDotnetToolOutdated {
    <# .NET global tools (lowercase ids) with a newer stable version on nuget.org; $null if dotnet is missing. #>
    [CmdletBinding()] param()
    $t = Invoke-DGDeviceTool -Name 'dotnet' -Arguments @('tool', 'list', '-g')
    if (-not $t.Found) { return $null }
    $out = foreach ($line in (($t.Output -split "`r?`n") | Select-Object -Skip 2)) {
        $parts = @($line -split '\s+' | Where-Object { $_ })
        if ($parts.Count -lt 2) { continue }
        $id = $parts[0].ToLowerInvariant(); $have = $null
        if (-not [version]::TryParse(($parts[1] -replace '[-+].*$', ''), [ref]$have)) { continue }
        try {
            $versions = @((Invoke-RestMethod -Uri "https://api.nuget.org/v3-flatcontainer/$id/index.json" -TimeoutSec 15 -ErrorAction Stop).versions | Where-Object { $_ -notmatch '-' })
            $latest = @($versions | ForEach-Object { $v = $null; if ([version]::TryParse($_, [ref]$v)) { $v } } | Sort-Object -Descending)[0]
            if ($latest -and $latest -gt $have) { $id }
        }
        catch { }
    }
    return , @($out)
}

function Test-DGElevated {
    [CmdletBinding()] param()
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Update-DGSessionPath {
    <# Picks up PATH entries added by installers (machine + user) so later items find new tools. #>
    $m = [Environment]::GetEnvironmentVariable('Path', 'Machine'); $u = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($m -split ';') + @($u -split ';') + @($env:Path -split ';') | Where-Object { $_ } | Select-Object -Unique) -join ';'
}

#endregion

#region Plan

function Get-DGDevicePlan {
    <#
        Read-only: every item with its State on this device: Present, Missing (will be installed),
        Check (missing, check-only: see Remedy), Blocked (its installer is missing, e.g. npm before
        Node.js; installed in a later run), NeedsAdmin (a setting that needs elevation).
    #>
    [CmdletBinding()] param()
    $items = @(Get-DGDeviceItem)
    $cache = @{}
    $elevated = $null
    foreach ($i in $items) {
        $state = 'Missing'; $detail = ''
        switch ($i.Kind) {
            'winget' {
                if (-not $cache.ContainsKey('winget')) { $cache['winget'] = Get-DGWingetInstalled }
                $ids = $cache['winget']
                if ($null -eq $ids) { $state = 'Blocked'; $detail = 'winget is not available' }
                elseif ($ids.Contains($i.Id) -or (Test-DGWingetPackage -Id $i.Id -Source $i.Source)) { $state = 'Present' }
            }
            'psmodule' { if (Test-DGPSModule -Name $i.Id -MinimumVersion $i.MinimumVersion) { $state = 'Present' } }
            'npm' {
                if (-not $cache.ContainsKey('npm')) { $cache['npm'] = Get-DGNpmGlobal }
                $have = $cache['npm']
                if ($null -eq $have) { $state = 'Blocked'; $detail = 'npm is not available yet (Node.js)' }
                elseif ($i.Id -in $have) { $state = 'Present' }
            }
            'dotnettool' {
                if (-not $cache.ContainsKey('dotnet')) { $cache['dotnet'] = Get-DGDotnetTool }
                $have = $cache['dotnet']
                if ($null -eq $have) { $state = 'Blocked'; $detail = 'dotnet is not available yet (.NET SDK)' }
                elseif ($i.Id.ToLowerInvariant() -in $have) { $state = 'Present' }
            }
            'command' { if (Test-DGCommand -Name $i.Id) { $state = 'Present' } }
            'windows' {
                $now = Get-DGWindowsSettingValue -Id $i.Id
                if ($i.Id -in 'executionPolicy', 'profileFolderName') { if ($now -eq [string]$i.Value) { $state = 'Present' } else { $detail = "now: $now" } }
                elseif ([bool]$now -eq [bool]$i.Value) { $state = 'Present' }
                if ($state -ne 'Present' -and $script:DGWindowsSettings[$i.Id].Admin) {
                    if ($null -eq $elevated) { $elevated = Test-DGElevated }
                    if (-not $elevated) { $state = 'NeedsAdmin'; $detail = 'set in one elevated step (a Windows prompt)' }
                }
            }
            'onedrive' {
                if (-not $cache.ContainsKey('onedrive')) { $cache['onedrive'] = @(Get-DGOneDriveAccount) }
                $acct = @($cache['onedrive'] | Where-Object { $_.Kind -eq $i.Id -and ($i.Id -eq 'personal' -or $_.TenantId -eq $i.TenantId) }) | Select-Object -First 1
                $parent = Split-Path -Parent $i.Folder
                $drive = [System.IO.Path]::GetPathRoot($i.Folder)
                $existing = if (Test-Path -LiteralPath $i.Folder -PathType Container) { " (the folder is already there: choose 'Use this location')" } else { '' }
                if ($acct -and (Test-DGSamePath $acct.Folder $i.Folder)) { $state = 'Present'; $detail = $i.Folder }
                elseif ($acct) { $state = 'Check'; $detail = "syncs to $($acct.Folder), not $($i.Folder): OneDrive settings > Account > Unlink this PC, then sign in again and choose $parent as the location" }
                elseif (-not (Test-Path -LiteralPath $drive)) { $state = 'Check'; $detail = "drive $drive is not on this device" }
                elseif ($i.Id -eq 'personal') { $state = 'Check'; $detail = "not signed in yet: in OneDrive setup choose Change location > $parent$existing" }
                elseif ((Get-DGOneDriveRootPolicy -TenantId $i.TenantId) -and (Test-DGSamePath (Get-DGOneDriveRootPolicy -TenantId $i.TenantId) $parent)) { $state = 'Check'; $detail = "location policy set to $parent; sign in to OneDrive with the work account$existing" }
                else {
                    $detail = "sets the OneDrive location policy (DefaultRootDir) to $parent, before the work account signs in"
                    if ($null -eq $elevated) { $elevated = Test-DGElevated }
                    if (-not $elevated) { $state = 'NeedsAdmin' }
                }
            }
            'git' {
                $now = Get-DGGitGlobal -Key $i.Id
                if ($null -eq $now) { $state = 'Blocked'; $detail = 'git is not available yet' }
                elseif ($now -eq $i.Value) { $state = 'Present' }
                elseif ($now) { $detail = "now: $now" }
            }
        }
        if ($state -eq 'Missing' -and $i.Detect -and (Test-DGDetect -Expression $i.Detect)) { $state = 'Present'; $detail = 'detected' }
        if ($state -in 'Missing', 'NeedsAdmin' -and -not $i.Install) { $state = 'Check'; $detail = $(if ($detail -and $i.Kind -eq 'windows') { "$detail; $($i.Remedy)" } else { $i.Remedy }) }
        $i | Select-Object *, @{ n = 'State'; e = { $state } }, @{ n = 'Detail'; e = { $detail } }
    }
}

#endregion

#region Apply

function Install-DGDeviceItem {
    <# Installs one item. Returns $true on success. Separate, so tests can replace it. #>
    [CmdletBinding()] param([Parameter(Mandatory)]$Item)
    $i = $Item
    switch ($i.Kind) {
        'winget' {
            $a = @('install', '--id', $i.Id, '--exact', '--source', $i.Source, '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity', '--silent')
            if ($i.Scope) { $a += @('--scope', $i.Scope) }
            if ($i.Override) { $a += @('--override', ($i.Override -replace '\{assets\}', ((Join-Path (Get-DGConfigRoot) 'assets') -replace '\\', '/'))) }
            $t = Invoke-DGDeviceTool -Name 'winget' -Arguments $a
            return ($t.ExitCode -eq 0 -or $t.Output -match 'already installed')
        }
        'psmodule' {
            $p = @{ Name = $i.Id; Scope = 'CurrentUser' }
            if (Get-Command Install-PSResource -ErrorAction SilentlyContinue) {
                if ($i.MinimumVersion) { $p.Version = "[$($i.MinimumVersion),)" }
                Install-PSResource @p -TrustRepository -Quiet -ErrorAction Stop
            }
            else {
                if ($i.MinimumVersion) { $p.MinimumVersion = $i.MinimumVersion }
                Install-Module @p -Force -AllowClobber -SkipPublisherCheck -ErrorAction Stop
            }
            return $true
        }
        'npm' { return ((Invoke-DGDeviceTool -Name 'npm' -Arguments @('install', '-g', $i.Id)).ExitCode -eq 0) }
        'dotnettool' { return ((Invoke-DGDeviceTool -Name 'dotnet' -Arguments @('tool', 'install', '-g', $i.Id)).ExitCode -eq 0) }
        'command' {
            $t = Invoke-DGDeviceTool -Name 'pwsh' -Arguments @('-NoProfile', '-NonInteractive', '-Command', $i.InstallCommand)
            return ($t.ExitCode -eq 0)
        }
        'windows' {
            if ($i.Id -eq 'executionPolicy') { Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy ([string]$i.Value) -Force; return $true }
            $s = $script:DGWindowsSettings[$i.Id]
            if (-not (Test-Path -LiteralPath $s.Path)) { New-Item -Path $s.Path -Force | Out-Null }
            New-ItemProperty -LiteralPath $s.Path -Name $s.Value -PropertyType DWord -Value ([int][bool]$i.Value) -Force | Out-Null
            return $true
        }
        'git' { return ((Invoke-DGDeviceTool -Name 'git' -Arguments @('config', '--global', $i.Id, $i.Value)).ExitCode -eq 0) }
        'onedrive' { & ([scriptblock]::Create((Get-DGOneDrivePolicyCommand $i))); return $true }
    }
}

function Update-DGDeviceItem {
    <# Upgrades one present item (winget, npm). Returns $true on success. Separate, so tests can replace it. #>
    [CmdletBinding()] param([Parameter(Mandatory)]$Item)
    $i = $Item
    switch ($i.Kind) {
        'winget' {
            $a = @('upgrade', '--id', $i.Id, '--exact', '--source', $i.Source, '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity', '--silent')
            $t = Invoke-DGDeviceTool -Name 'winget' -Arguments $a
            return ($t.ExitCode -eq 0)
        }
        'npm' { return ((Invoke-DGDeviceTool -Name 'npm' -Arguments @('install', '-g', "$($i.Id)@latest")).ExitCode -eq 0) }
        'psmodule' {
            if (Get-Command Update-PSResource -ErrorAction SilentlyContinue) { Update-PSResource -Name $i.Id -Scope CurrentUser -TrustRepository -Quiet -ErrorAction Stop }
            else { Update-Module -Name $i.Id -Scope CurrentUser -Force -ErrorAction Stop }
            return $true
        }
        'dotnettool' { return ((Invoke-DGDeviceTool -Name 'dotnet' -Arguments @('tool', 'update', '-g', $i.Id)).ExitCode -eq 0) }
        default { return $false }
    }
}

function Invoke-DGElevatedSetting {
    <# Sets Windows settings that need administrator rights in one elevated PowerShell (one prompt). #>
    [CmdletBinding()] param([Parameter(Mandatory)][object[]]$Item)
    $lines = foreach ($i in $Item) {
        if ($i.Kind -eq 'onedrive') { Get-DGOneDrivePolicyCommand $i; continue }
        $s = $script:DGWindowsSettings[$i.Id]
        "if (-not (Test-Path '$($s.Path)')) { New-Item -Path '$($s.Path)' -Force | Out-Null }; New-ItemProperty -LiteralPath '$($s.Path)' -Name '$($s.Value)' -PropertyType DWord -Value $([int][bool]$i.Value) -Force | Out-Null"
    }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(($lines -join "`n")))
    $pwsh = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
    $p = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded) -Verb RunAs -Wait -PassThru -WindowStyle Hidden
    return ($p.ExitCode -eq 0)
}

function Invoke-DGDeviceProvision {
    <#
        dg-device: installs what this device's manifest wants and it lacks, in manifest order; never
        removes anything. -WhatIf only shows the plan. Settings that need administrator rights are
        applied together in one elevated step. Re-running on a complete device changes nothing.
        -Upgrade also upgrades manifest items that have a newer version (winget, npm, PowerShell module
        and .NET tool items that DeviceGuider installs; never other software, never check-only items).
        -Export <file> writes this device's winget items as a WinGet Configuration file instead.
    #>
    [CmdletBinding(SupportsShouldProcess)] param([switch]$Upgrade, [string]$Export, [switch]$PassThru)
    if ($Export) { return (Export-DGDeviceConfiguration -Path $Export) }
    $plan = @(Get-DGDevicePlan)
    $results = [System.Collections.Generic.List[object]]::new()
    $admin = [System.Collections.Generic.List[object]]::new()
    foreach ($p in $plan) {
        $r = [ordered]@{ Origin = $p.Origin; AlsoFrom = @($p.AlsoFrom); Kind = $p.Kind; Name = $p.Name; State = $p.State; Result = ''; Detail = $p.Detail }
        if ($p.State -eq 'Blocked' -and $p.Install) {
            # An earlier item (Node.js, the .NET SDK, git) may just have installed the tool this needs.
            Update-DGSessionPath
            $again = Get-DGDevicePlanItem -Item $p
            if ($again -ne 'Blocked') { $r.State = $again }
        }
        switch ($r.State) {
            'Present' { $r.Result = 'OK' }
            'Check' { $r.Result = 'Check'; $r.Detail = $(if ($p.Detail) { $p.Detail } else { $p.Remedy }) }
            'Blocked' { $r.Result = 'Blocked' }
            'NeedsAdmin' { $admin.Add($p); $r.Result = $(if ($WhatIfPreference) { 'WouldSet' } else { 'Pending' }) }
            'Missing' {
                if ($PSCmdlet.ShouldProcess("$($p.Kind) $($p.Name)", 'Install')) {
                    Write-Host "  installing $($p.Kind) $($p.Name)..." -ForegroundColor Cyan
                    $ok = $false; try { $ok = Install-DGDeviceItem -Item $p } catch { $r.Detail = $_.Exception.Message }
                    $r.Result = if ($ok) { 'Installed' } else { 'Failed' }
                    if ($ok -and $p.Kind -in 'winget', 'command') { Update-DGSessionPath }
                }
                else { $r.Result = 'WouldInstall' }
            }
        }
        $results.Add([pscustomobject]$r)
    }
    if ($Upgrade) {
        $outdated = @{}
        for ($n = 0; $n -lt $plan.Count; $n++) {
            $p = $plan[$n]; $r = $results[$n]
            if ($r.Result -ne 'OK' -or -not $p.Install -or $p.Kind -notin 'winget', 'npm', 'psmodule', 'dotnettool') { continue }
            if (-not $outdated.ContainsKey($p.Kind)) {
                $outdated[$p.Kind] = switch ($p.Kind) {
                    'winget' { Get-DGWingetUpgradable }
                    'npm' { Get-DGNpmOutdated }
                    # A scriptblock, not 'ForEach-Object Id': under -WhatIf the member form reports each property read.
                    'psmodule' { Get-DGPSModuleOutdated -Name @($plan | Where-Object { $_.Kind -eq 'psmodule' -and $_.Install } | ForEach-Object { $_.Id }) }
                    'dotnettool' { Get-DGDotnetToolOutdated }
                }
            }
            $have = $outdated[$p.Kind]
            if ($null -eq $have -or -not @($have | Where-Object { $_ -eq $p.Id }).Count) { continue }
            if ($PSCmdlet.ShouldProcess("$($p.Kind) $($p.Name)", 'Upgrade')) {
                Write-Host "  upgrading $($p.Kind) $($p.Name)..." -ForegroundColor Cyan
                $ok = $false; try { $ok = Update-DGDeviceItem -Item $p } catch { $r.Detail = $_.Exception.Message }
                $r.Result = if ($ok) { 'Upgraded' } else { 'Failed' }
                if (-not $ok -and -not $r.Detail) { $r.Detail = 'upgrade failed' }
            }
            else { $r.Result = 'WouldUpgrade'; $r.Detail = 'newer version available' }
        }
    }
    if ($admin.Count -and -not $WhatIfPreference -and $PSCmdlet.ShouldProcess("$($admin.Count) Windows setting(s)", 'Set with administrator rights')) {
        $ok = $false; try { $ok = Invoke-DGElevatedSetting -Item $admin } catch { }
        foreach ($r in $results | Where-Object { $_.Result -eq 'Pending' }) { $r.Result = if ($ok) { 'Set' } else { 'Failed' }; $r.Detail = ''; if (-not $ok) { $r.Detail = 'the elevated step was declined or failed' } }
    }
    if ($PassThru) { return $results }
    Write-DGDeviceReport $results
}

function Get-DGDevicePlanItem([object]$Item) {
    <# Re-checks one Blocked item after PATH changed: returns its new State. #>
    switch ($Item.Kind) {
        'npm' { $h = Get-DGNpmGlobal; if ($null -eq $h) { 'Blocked' } elseif ($Item.Id -in $h) { 'Present' } else { 'Missing' } }
        'dotnettool' { $h = Get-DGDotnetTool; if ($null -eq $h) { 'Blocked' } elseif ($Item.Id.ToLowerInvariant() -in $h) { 'Present' } else { 'Missing' } }
        'git' { $v = Get-DGGitGlobal -Key $Item.Id; if ($null -eq $v) { 'Blocked' } elseif ($v -eq $Item.Value) { 'Present' } else { 'Missing' } }
        'winget' { if (Test-DGWingetPackage -Id $Item.Id -Source $Item.Source) { 'Present' } elseif (Get-Command winget -ErrorAction SilentlyContinue) { 'Missing' } else { 'Blocked' } }
        default { 'Blocked' }
    }
}

function Expand-DGDeviceOrigin {
    <# One entry per origin: an item wanted by base and by k72 and opus appears under all three. #>
    param([object[]]$Item)
    foreach ($i in $Item) {
        foreach ($o in @($i.Origin) + @($i.AlsoFrom)) { $i | Select-Object * -ExcludeProperty Origin | Select-Object @{ n = 'Origin'; e = { $o } }, * }
    }
}

function Write-DGDeviceReport {
    param([object[]]$Results)
    $color = @{ OK = 'Green'; Installed = 'Green'; Set = 'Green'; Upgraded = 'Green'; WouldInstall = 'Cyan'; WouldSet = 'Cyan'; WouldUpgrade = 'Cyan'; Check = 'Yellow'; Blocked = 'Yellow'; Pending = 'Yellow'; Failed = 'Red' }
    $roles = Get-DGDeviceRole
    Write-Host ''
    Write-Host "Device manifest: roles $($roles.Roles -join ', ')$(if (-not $roles.Chosen) { ' (not chosen yet: dg-device-roles <role>)' })" -ForegroundColor White
    # Each role and workspace lists everything it wants; an item wanted by several is installed once.
    foreach ($g in Expand-DGDeviceOrigin $Results | Group-Object Origin) {
        Write-Host "  $($g.Name)" -ForegroundColor White
        foreach ($r in $g.Group) {
            Write-Host ('    {0,-13} {1,-10} {2}' -f $r.Result, $r.Kind, $r.Name) -NoNewline -ForegroundColor $color[$r.Result]
            if ($r.Detail -and $r.Result -ne 'OK') { Write-Host "  - $($r.Detail)" -ForegroundColor Gray } else { Write-Host '' }
        }
    }
    $n = @($Results | Where-Object Result -in 'WouldInstall', 'WouldSet').Count
    $bad = @($Results | Where-Object Result -in 'Failed', 'Blocked', 'Check').Count
    $done = @($Results | Where-Object Result -in 'Installed', 'Set').Count
    $up = @($Results | Where-Object Result -eq 'Upgraded').Count
    $wouldUp = @($Results | Where-Object Result -eq 'WouldUpgrade').Count
    Write-Host ''
    Write-Host "$(@($Results).Count) distinct items: $(@($Results | Where-Object Result -in 'OK').Count) present$(if ($done) { ", $done installed or set now" })$(if ($up) { ", $up upgraded" })$(if ($n) { ", $n to install or set" })$(if ($wouldUp) { ", $wouldUp to upgrade" })$(if ($bad) { ", $bad need attention" })" -ForegroundColor White
    Write-Host ''
}

function Export-DGDeviceConfiguration {
    <#
        dg-device -Export <file>: this device's winget items (its roles and workspaces) as a WinGet
        Configuration file (configuration schema 0.2, Microsoft.WinGet.DSC/WinGetPackage), for
        'winget configure test|show' and for devices without DeviceGuider. Other item kinds, check-only
        items and installer overrides have no equivalent and are listed as comments. Probes nothing.
    #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Mandatory)][string]$Path)
    $items = @(Get-DGDeviceItem)
    $q = { param($s) "'" + ([string]$s -replace "'", "''") + "'" }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('# yaml-language-server: $schema=https://aka.ms/configuration-dsc-schema/0.2')
    $lines.Add("# Generated by DeviceGuider $(Get-DGVersion) (dg-device -Export) for roles: $((Get-DGDeviceRole).Roles -join ', ').")
    $lines.Add('# Apply with: winget configure -f <this file>   Check with: winget configure test -f <this file>')
    $skipped = @($items | Where-Object { $_.Kind -ne 'winget' -or -not $_.Install })
    foreach ($s in $skipped) { $lines.Add("# not exported: $($s.Kind) $($s.Name)$(if (-not $s.Install) { ' (check-only)' } else { ' (no WinGet Configuration equivalent)' })") }
    $lines.Add('properties:')
    $lines.Add('  configurationVersion: 0.2.0')
    $lines.Add('  resources:')
    foreach ($i in @($items | Where-Object { $_.Kind -eq 'winget' -and $_.Install })) {
        $lines.Add('    - resource: Microsoft.WinGet.DSC/WinGetPackage')
        $lines.Add("      id: $(& $q $i.Id)")
        $lines.Add('      directives:')
        $lines.Add("        description: $(& $q "Install $($i.Name)")")
        $lines.Add('      settings:')
        $lines.Add("        id: $(& $q $i.Id)")
        $lines.Add("        source: $($i.Source)")
        if ($i.Override) { $lines.Add('        # DeviceGuider installs this with an installer override, which is not exported.') }
    }
    $full = [System.IO.Path]::GetFullPath((Expand-DGPath $Path))
    if ($PSCmdlet.ShouldProcess($full, 'Write WinGet Configuration file')) {
        $dir = Split-Path -Parent $full
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::WriteAllText($full, (($lines -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($false))
    }
    return $full
}

Set-Alias -Name dg-device -Value Invoke-DGDeviceProvision
Set-Alias -Name dg-device-roles -Value Set-DGDeviceRole

#endregion

#region Checks

function Test-DGDeviceState {
    <# Rows for dg-map and dg-doctor: 'Device apps' per workspace column and '(device)' for the roles. #>
    [CmdletBinding()] param()
    $plan = @(Expand-DGDeviceOrigin @(Get-DGDevicePlan))
    foreach ($g in $plan | Group-Object { if ($_.Origin -like 'ws:*') { $_.Origin.Substring(3) } else { '(device)' } }) {
        # Roles share the (device) column: an item in two roles counts once there.
        $g = [pscustomobject]@{ Name = $g.Name; Group = @($g.Group | Sort-Object { "$($_.Kind):$($_.Name)" } -Unique); Count = 0 }; $g.Count = $g.Group.Count
        $missing = @($g.Group | Where-Object State -in 'Missing', 'Blocked', 'NeedsAdmin')
        $check = @($g.Group | Where-Object State -eq 'Check')
        $label = if ($g.Name -eq '(device)') { "roles $((Get-DGDeviceRole).Roles -join ', ')" } else { "workspace $($g.Name)" }
        if ($missing) { [pscustomobject]@{ PSTypeName = 'DeviceGuider.ContextResult'; Workspace = $g.Name; Service = 'Device apps'; State = 'Missing'; Summary = "$($missing.Count) of $($g.Count) missing"; Detail = "$label; missing: $($missing.Name -join ', ')"; Remedy = 'dg-device -WhatIf, then dg-device' } }
        elseif ($check) { [pscustomobject]@{ PSTypeName = 'DeviceGuider.ContextResult'; Workspace = $g.Name; Service = 'Device apps'; State = 'Warn'; Summary = "$($check.Count) to check"; Detail = "$label; " + (($check | ForEach-Object { "$($_.Name): $(if ($_.Detail) { $_.Detail } else { $_.Remedy })" }) -join '; '); Remedy = 'dg-device -WhatIf' } }
        else { [pscustomobject]@{ PSTypeName = 'DeviceGuider.ContextResult'; Workspace = $g.Name; Service = 'Device apps'; State = 'OK'; Summary = "$($g.Count) present"; Detail = $label; Remedy = '' } }
    }
}

Register-DGProvider -Name 'Apps' -Order 45 -Status {
    $r = Get-DGDeviceRole
    [ordered]@{ DeviceRoles = "$($r.Roles -join ', ')$(if (-not $r.Chosen) { ' (not chosen)' })" }
} -Doctor {
    param([switch]$SkipIdentity)
    try { $null = @(Get-DGDeviceItem) } catch { New-DGCheck 'Apps' 'Device manifest' FAIL $_.Exception.Message 'Fix config/devices.json or the workspace definitions, then re-run Install.ps1.'; return }
    $r = Get-DGDeviceRole
    New-DGCheck 'Apps' 'Roles' $(if ($r.Chosen) { 'OK' } else { 'INFO' }) "$($r.Roles -join ', ')$(if (-not $r.Chosen) { ' (not chosen: dg-device-roles <role>)' })"
    if ($SkipIdentity) { New-DGCheck 'Apps' 'Apps' INFO 'skipped'; return }
    $map = @{ OK = 'OK'; Warn = 'WARN'; Missing = 'WARN' }
    foreach ($row in Test-DGDeviceState) { New-DGCheck 'Apps' "$($row.Workspace) apps" $map[$row.State] "$($row.Summary) - $($row.Detail)" $row.Remedy }
}

#endregion

Export-ModuleMember -Function * -Alias dg-device, dg-device-roles
