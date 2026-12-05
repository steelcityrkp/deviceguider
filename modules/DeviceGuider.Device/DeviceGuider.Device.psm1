#Requires -Version 7.2
<#
    DeviceGuider.Device
    The device manifest: which applications, tools and settings a device should have. Desired state
    comes from roles in config/devices.json (every device has 'base'; device.json chooses more, such
    as 'dev') plus the 'device' section of each workspace definition in this device's registry.

    - dg-device -WhatIf   what is present and what would be installed (read-only)
    - dg-device           installs what is missing; never removes or upgrades anything
    - dg-device-roles     chooses this device's roles (device.json)

    Item kinds: winget (packages, including Store ones), psmodule (PowerShell Gallery, current user),
    npm (global packages), dotnettool (.NET global tools), command (a program on PATH, with an
    optional install command from the configuration), windows (named Windows settings), git (global
    git settings). An item may add 'roles' (only on devices with one of them) and 'detect', a PowerShell test that finds it when its own probe cannot
    (an app installed outside winget). Any item can be check-only ("install": false) with a "remedy" to show instead.
#>
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Core\DeviceGuider.Core.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Workspaces\DeviceGuider.Workspaces.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Context\DeviceGuider.Context.psm1')

$script:DGDeviceKinds = 'winget', 'psmodule', 'npm', 'dotnettool', 'command', 'windows', 'git'
# Windows settings DeviceGuider knows how to read and set. Admin = needs an elevated process.
$script:DGWindowsSettings = @{
    longPaths       = @{ Name = 'Long paths'; Admin = $true; Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'; Value = 'LongPathsEnabled' }
    developerMode   = @{ Name = 'Developer mode'; Admin = $true; Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock'; Value = 'AllowDevelopmentWithoutDevLicense' }
    executionPolicy = @{ Name = 'Execution policy (current user)'; Admin = $false }
}

#region Desired state

function Get-DGDeviceManifestPath { [CmdletBinding()] param() Join-Path (Get-DGConfigRoot) 'devices.json' }

function ConvertTo-DGDeviceItem {
    <# Validates one manifest item and normalizes it. $Origin: 'role:<name>' or 'ws:<id>'. #>
    param($Raw, [string]$Origin, [string]$What)
    $p = { param($n) Get-DGDefinitionProp $Raw $n }
    $kind = [string](& $p 'kind'); $id = [string](& $p 'id')
    if ($kind -notin $script:DGDeviceKinds) { throw "${What}: item kind '$kind' is not one of $($script:DGDeviceKinds -join ', ')." }
    if (-not $id) { throw "${What}: every item needs an 'id' ($kind)." }
    $known = 'kind', 'id', 'name', 'install', 'remedy', 'description', 'source', 'scope', 'override', 'minimumVersion', 'installCommand', 'value', 'detect', 'roles'
    foreach ($k in @($Raw.PSObject.Properties | ForEach-Object { $_.Name })) { if ($k -notin $known) { throw "${What}: item '$id' has an unknown field '$k'." } }
    $install = & $p 'install'; $install = if ($null -eq $install) { $true } else { [bool]$install }
    $item = [ordered]@{
        Origin = $Origin; Kind = $kind; Id = $id; Name = $(if (& $p 'name') { [string](& $p 'name') } else { $id })
        Install = $install; Remedy = [string](& $p 'remedy'); Source = ''; Scope = ''; Override = ''; MinimumVersion = ''; InstallCommand = ''; Value = $null; Detect = [string](& $p 'detect'); Roles = @(& $p 'roles' | Where-Object { $_ } | ForEach-Object { [string]$_ })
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
            if ($id -ne 'executionPolicy' -and $item.Value -isnot [bool]) { throw "${What}: Windows setting '$id' needs true or false." }
            $item.Name = if (& $p 'name') { [string](& $p 'name') } else { $script:DGWindowsSettings[$id].Name }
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
    foreach ($k in @($j.PSObject.Properties | ForEach-Object { $_.Name })) { if ($k -notin 'schemaVersion', 'description', 'roles') { throw "${what}: unknown field '$k'." } }
    $r = Get-DGDefinitionProp $j 'roles'
    foreach ($role in @(if ($r) { $r.PSObject.Properties })) {
        if ($role.Name -notmatch '^[a-z][a-z0-9-]*$') { throw "${what}: role name '$($role.Name)' must be lowercase letters, digits and '-'." }
        $items = @(foreach ($i in @(Get-DGDefinitionProp $role.Value 'items' | Where-Object { $null -ne $_ })) { ConvertTo-DGDeviceItem $i "role:$($role.Name)" "$what, role '$($role.Name)'" })
        $roles[$role.Name] = [pscustomobject]@{ Description = [string](Get-DGDefinitionProp $role.Value 'description'); Items = $items }
    }
    return $roles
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
        foreach ($raw in $d.Device.Items) { ConvertTo-DGDeviceItem $raw "ws:$($d.Workspace)" "Workspace definition '$($d.Workspace).json', device" }
    }
}

function Test-DGDeviceManifest {
    <# Validates devices.json and every workspace's device section (Install.ps1 runs this before installing). #>
    [CmdletBinding()] param()
    $null = Get-DGDeviceManifest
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
    $seen = @{}
    foreach ($i in $all) {
        $key = "$($i.Kind):$($i.Id)".ToLowerInvariant()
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

function Get-DGWindowsSettingValue {
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Id)
    if ($Id -eq 'executionPolicy') { return [string](Get-ExecutionPolicy -Scope CurrentUser) }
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
                if ($i.Id -eq 'executionPolicy') { if ($now -eq [string]$i.Value) { $state = 'Present' } else { $detail = "now: $now" } }
                elseif ([bool]$now -eq [bool]$i.Value) { $state = 'Present' }
                if ($state -ne 'Present' -and $script:DGWindowsSettings[$i.Id].Admin) {
                    if ($null -eq $elevated) { $elevated = Test-DGElevated }
                    if (-not $elevated) { $state = 'NeedsAdmin'; $detail = 'set in one elevated step (a Windows prompt)' }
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
        if ($state -in 'Missing', 'NeedsAdmin' -and -not $i.Install) { $state = 'Check'; $detail = $i.Remedy }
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
    }
}

function Invoke-DGElevatedSetting {
    <# Sets Windows settings that need administrator rights in one elevated PowerShell (one prompt). #>
    [CmdletBinding()] param([Parameter(Mandatory)][object[]]$Item)
    $lines = foreach ($i in $Item) {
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
        removes or upgrades. -WhatIf only shows the plan. Settings that need administrator rights are
        applied together in one elevated step. Re-running on a complete device changes nothing.
    #>
    [CmdletBinding(SupportsShouldProcess)] param([switch]$PassThru)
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
            'Check' { $r.Result = 'Check'; $r.Detail = $p.Remedy }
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
    $color = @{ OK = 'Green'; Installed = 'Green'; Set = 'Green'; WouldInstall = 'Cyan'; WouldSet = 'Cyan'; Check = 'Yellow'; Blocked = 'Yellow'; Pending = 'Yellow'; Failed = 'Red' }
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
    Write-Host ''
    Write-Host "$(@($Results).Count) distinct items: $(@($Results | Where-Object Result -in 'OK').Count) present$(if ($done) { ", $done installed or set now" })$(if ($n) { ", $n to install or set" })$(if ($bad) { ", $bad need attention" })" -ForegroundColor White
    Write-Host ''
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
        elseif ($check) { [pscustomobject]@{ PSTypeName = 'DeviceGuider.ContextResult'; Workspace = $g.Name; Service = 'Device apps'; State = 'Warn'; Summary = "$($check.Count) to check"; Detail = "$label; " + (($check | ForEach-Object { "$($_.Name): $($_.Remedy)" }) -join '; '); Remedy = 'dg-device -WhatIf' } }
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
