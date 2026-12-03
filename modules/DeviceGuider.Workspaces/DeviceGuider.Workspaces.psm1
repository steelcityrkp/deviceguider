#Requires -Version 7.2
<#
    DeviceGuider.Workspaces
    Provider-independent workspace registry: resolution of portable workspace
    definitions against the device's workspace root, navigation, status and diagnostics.
#>
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Core\DeviceGuider.Core.psm1')

$script:ValidTypes = @('personal', 'organization')

function Get-DGWorkspaceRegistry {
    <# Loads and validates config/workspaces.json. #>
    [CmdletBinding()] param()
    $path = Join-Path (Get-DGConfigRoot) 'workspaces.json'
    $reg = Read-DGJson -Path $path -Description 'Workspace registry'
    if ($reg.schemaVersion -ne 1) { throw "Workspace registry '$path' has unsupported schemaVersion '$($reg.schemaVersion)'." }
    $seenIds = @{}; $seenDirs = @{}
    foreach ($w in @($reg.workspaces)) {
        foreach ($field in 'id', 'name', 'directory', 'type') {
            if (-not (($null -ne $w.PSObject.Properties[$field])) -or [string]::IsNullOrWhiteSpace($w.$field)) {
                throw "Workspace registry '$path': a workspace is missing '$field'."
            }
        }
        if ($w.id -cnotmatch '^[a-z0-9][a-z0-9-]*$') { throw "Workspace registry: invalid id '$($w.id)' (lowercase letters, digits, '-')." }
        if ($w.type -notin $script:ValidTypes) { throw "Workspace registry: workspace '$($w.id)' has invalid type '$($w.type)' (expected: $($script:ValidTypes -join ', '))." }
        if ([System.IO.Path]::IsPathRooted($w.directory) -or $w.directory -match '(^|[\\/])\.\.?([\\/]|$)' -or $w.directory -match '[\\/]') {
            throw "Workspace registry: workspace '$($w.id)' directory '$($w.directory)' must be a single relative directory name."
        }
        if ($seenIds.ContainsKey($w.id)) { throw "Workspace registry: duplicate id '$($w.id)'." }
        if ($seenDirs.ContainsKey($w.directory.ToLowerInvariant())) { throw "Workspace registry: duplicate directory '$($w.directory)'." }
        $seenIds[$w.id] = $true; $seenDirs[$w.directory.ToLowerInvariant()] = $true
    }
    if ($seenIds.Count -eq 0) { throw "Workspace registry '$path' defines no workspaces." }
    return $reg
}

function Get-DGWorkspace {
    <#
        Resolves workspaces against the device's workspace root.
        -WorkspaceRoot overrides the device profile (used by the installer and tests).
    #>
    [CmdletBinding()]
    param([string]$Id, [string]$WorkspaceRoot)
    $reg = Get-DGWorkspaceRegistry
    if (-not $WorkspaceRoot) { $WorkspaceRoot = (Get-DGDevice).workspaceRoot }
    $root = Expand-DGPath $WorkspaceRoot
    $all = foreach ($w in @($reg.workspaces)) {
        [pscustomobject]@{
            PSTypeName  = 'DeviceGuider.Workspace'
            Id          = [string]$w.id
            Name        = [string]$w.name
            Type        = [string]$w.type
            Directory   = [string]$w.directory
            Path        = [System.IO.Path]::Join($root, $w.directory)
            Root        = $root
            Description = if (($null -ne $w.PSObject.Properties['description'])) { [string]$w.description } else { '' }
        }
    }
    if (-not $Id) { return $all }
    $match = $all | Where-Object Id -eq $Id
    if (-not $match) { throw "Unknown workspace '$Id'. Known workspaces: $(($all.Id) -join ', ')." }
    return $match
}

function Resolve-DGWorkspaceForPath {
    <# Returns the workspace that physically contains Path (links resolved), or $null. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [object[]]$Workspaces = (Get-DGWorkspace))
    $real = Resolve-DGRealPath $Path
    foreach ($w in $Workspaces) {
        $wreal = Resolve-DGRealPath $w.Path
        if (Test-DGPathWithin -Path $real -Root $wreal) { return $w }
    }
    return $null
}

function Set-DGWorkspaceLocation {
    <# Implementation of ws-<id>. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id)
    $w = Get-DGWorkspace -Id $Id
    if (-not (Test-Path -LiteralPath $w.Path -PathType Container)) {
        throw "Workspace '$Id' directory does not exist: $($w.Path). Run ws-doctor."
    }
    Set-Location -LiteralPath $w.Path
}

function Get-DGWorkspaceStatus {
    <# ws-status #>
    [CmdletBinding()] param()
    $here = (Get-Location -PSProvider FileSystem).ProviderPath
    $current = Resolve-DGWorkspaceForPath -Path $here
    foreach ($w in Get-DGWorkspace) {
        $exists = Test-Path -LiteralPath $w.Path -PathType Container
        $item = if ($exists) { Get-Item -LiteralPath $w.Path -Force } else { $null }
        $repos = if ($exists) {
            @(Get-ChildItem -LiteralPath $w.Path -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName '.git') }).Count
        } else { 0 }
        [pscustomobject]@{
            PSTypeName   = 'DeviceGuider.WorkspaceStatus'
            Current      = if ($current -and $current.Id -eq $w.Id) { '*' } else { '' }
            Id           = $w.Id
            Name         = $w.Name
            Type         = $w.Type
            Path         = $w.Path
            Exists       = $exists
            Link         = if ($item -and $item.LinkType) { "$($item.LinkType) -> $(@($item.Target)[0])" } else { '' }
            Repositories = $repos
        }
    }
}

function Test-DGWorkspaceSet {
    <# Workspace diagnostics as check objects. #>
    [CmdletBinding()] param()
    $area = 'Workspaces'
    try { $reg = Get-DGWorkspaceRegistry; New-DGCheck $area 'Registry' OK "$(@($reg.workspaces).Count) workspaces defined" }
    catch { New-DGCheck $area 'Registry' FAIL $_.Exception.Message 'Fix config/workspaces.json in the source repository and re-run Install.ps1.'; return }
    try { $device = Get-DGDevice } catch { New-DGCheck $area 'Device profile' FAIL $_.Exception.Message; return }
    $root = $device.workspaceRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        New-DGCheck $area 'Workspace root' FAIL "Missing: $root" 'Create it or re-run Install.ps1 -WorkspaceRoot <path>.'
        return
    }
    $workspaces = @(Get-DGWorkspace)
    $reals = @{}
    foreach ($w in $workspaces) {
        $name = "$($w.Id) ($($w.Name))"
        if (-not (Test-Path -LiteralPath $w.Path)) {
            New-DGCheck $area $name FAIL "Missing: $($w.Path)" "Create the directory, or run Install.ps1 -CreateMissingWorkspaces."
            continue
        }
        if (-not (Test-Path -LiteralPath $w.Path -PathType Container)) {
            New-DGCheck $area $name FAIL "Not a directory: $($w.Path)"
            continue
        }
        $item = Get-Item -LiteralPath $w.Path -Force
        $real = Resolve-DGRealPath $w.Path
        $reals[$w.Id] = $real
        if ($item.LinkType) { New-DGCheck $area $name WARN "$($w.Path) is a $($item.LinkType) to $real" 'Links are allowed but make workspace boundaries less obvious.' }
        else { New-DGCheck $area $name OK $w.Path }
    }
    foreach ($a in $reals.Keys) {
        foreach ($b in $reals.Keys) {
            if ($a -ne $b -and (Test-DGPathWithin -Path $reals[$a] -Root $reals[$b])) {
                New-DGCheck $area "Boundary $a/$b" FAIL "Workspace '$a' physically resolves inside workspace '$b' ($($reals[$a]))." 'Remove the link or correct the registry; workspaces must not nest.'
            }
        }
    }
    # Unregistered top-level directories are informational only.
    $known = $workspaces.Directory
    $others = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin $known -and -not $_.Name.StartsWith('.') })
    if ($others) { New-DGCheck $area 'Unregistered directories' INFO "Under $root : $($others.Name -join ', ')" }
}

function Invoke-DGWorkspaceDoctor {
    <# ws-doctor #>
    [CmdletBinding()] param([switch]$PassThru)
    $checks = @(Test-DGWorkspaceSet)
    if ($PassThru) { return $checks }
    Write-DGCheckReport -Checks $checks -Title 'DeviceGuider workspace doctor'
}

function Initialize-DGWorkspaceCommands {
    <# Creates the global ws-<id> navigation functions from the registry. #>
    [CmdletBinding()] param()
    foreach ($w in @((Get-DGWorkspaceRegistry).workspaces)) {
        $body = [scriptblock]::Create("Set-DGWorkspaceLocation -Id '$($w.id)'")
        Set-Item -Path "function:global:ws-$($w.id)" -Value $body
    }
}

Register-DGProvider -Name 'Workspaces' -Order 10 -Status {
    $ws = @(Get-DGWorkspace)
    $cur = Resolve-DGWorkspaceForPath -Path (Get-Location -PSProvider FileSystem).ProviderPath -Workspaces $ws
    [ordered]@{
        Workspaces       = ($ws | ForEach-Object { "$($_.Id)=$($_.Directory)" }) -join ', '
        CurrentWorkspace = if ($cur) { $cur.Id } else { '(none)' }
    }
} -Doctor { param([switch]$SkipIdentity) Test-DGWorkspaceSet }

Set-Alias -Name ws-status -Value Get-DGWorkspaceStatus
Set-Alias -Name ws-doctor -Value Invoke-DGWorkspaceDoctor

Export-ModuleMember -Function * -Alias ws-status, ws-doctor
