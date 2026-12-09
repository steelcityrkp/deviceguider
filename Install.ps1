#Requires -Version 7.2
<#
.SYNOPSIS
    Installs (or updates) the DeviceGuider runtime on this device. Idempotent.

.DESCRIPTION
    Discover -> Plan -> Apply -> Verify.

    * Copies the engine (modules, operations, loader) from this repository and your
      configuration (*.json from -ConfigPath, typically a folder in your own private
      configuration repository) to <InstallRoot>\runtime, staged and validated before it
      replaces the previous runtime, which is kept as runtime.previous for -Rollback.
    * Writes the machine-local device profile <InstallRoot>\device.json (unknown fields kept).
    * Creates missing Claude configuration directories (existing ones are adopted untouched).
    * Adds/updates one marked block in the PowerShell profile (backed up first; all other
      profile content is preserved).
    * Never touches the legacy Claude environment, workspace contents or credentials.

.EXAMPLE
    .\Install.ps1 -ConfigPath '..\my-deviceguider-config\config' -WorkspaceRoot 'C:\Source\Repos'
.EXAMPLE
    .\Install.ps1                    # update: reuses the recorded configuration path and workspace root
.EXAMPLE
    .\Install.ps1 -WhatIf            # show the plan only
.EXAMPLE
    .\Install.ps1 -Rollback          # restore the previously installed runtime
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Install')]
param(
    [Parameter(ParameterSetName = 'Install', Position = 0)][string]$WorkspaceRoot,
    [Parameter(ParameterSetName = 'Install')][string]$ConfigPath,
    [string]$InstallRoot,
    [Parameter(ParameterSetName = 'Install')][Parameter(ParameterSetName = 'Uninstall')][string]$ProfilePath,
    [Parameter(ParameterSetName = 'Install')][switch]$SkipProfile,
    [Parameter(ParameterSetName = 'Install')][switch]$CreateMissingWorkspaces,
    [Parameter(ParameterSetName = 'Install')][switch]$SkipVerify,
    [Parameter(ParameterSetName = 'Rollback', Mandatory)][switch]$Rollback,
    [Parameter(ParameterSetName = 'Uninstall', Mandatory)][switch]$Uninstall
)
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$BlockStart = '# >>> DeviceGuider >>>'
$BlockEnd = '# <<< DeviceGuider <<<'
$RuntimeItems = @('VERSION', 'DeviceGuider.Profile.ps1', 'modules', 'operations')
$RequiredConfig = @('workspaces.json', 'claude.json')
$Source = $PSScriptRoot
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

function Write-Step([string]$Text, [string]$Color = 'White') { Write-Host $Text -ForegroundColor $Color }

$defaultInstallRoot = Join-Path $env:LOCALAPPDATA 'DeviceGuider'
if (-not $InstallRoot) { $InstallRoot = if ($env:DG_HOME) { $env:DG_HOME } else { $defaultInstallRoot } }
$InstallRoot = [System.IO.Path]::GetFullPath($InstallRoot)
$Runtime = Join-Path $InstallRoot 'runtime'
$Previous = Join-Path $InstallRoot 'runtime.previous'
$DevicePath = Join-Path $InstallRoot 'device.json'
$BackupDir = Join-Path $InstallRoot 'backups'
if (-not $ProfilePath) { $ProfilePath = $PROFILE.CurrentUserAllHosts }
$ProfilePath = [System.IO.Path]::GetFullPath($ProfilePath)

function Read-Json([string]$Path) { Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json -Depth 32 }
function Write-Json([string]$Path, $Object) {
    $tmp = "$Path.tmp-$PID"
    [System.IO.File]::WriteAllText($tmp, ($Object | ConvertTo-Json -Depth 32) + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}
function Expand-UserPath([string]$Path) {
    $p = [Environment]::ExpandEnvironmentVariables($Path)
    if ($p -eq '~' -or $p -match '^~[\\/]') { $p = Join-Path $HOME $p.Substring([Math]::Min(2, $p.Length)) }
    [System.IO.Path]::GetFullPath($p).TrimEnd('\', '/')
}

# Profile text helpers --------------------------------------------------------------------
function Read-ProfileText([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]@{ Text = ''; Bom = $false; Exists = $false } }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    [pscustomobject]@{ Text = [System.IO.File]::ReadAllText($Path); Bom = $bom; Exists = $true }
}
function Get-ProfileBlock {
    $lines = @(
        $BlockStart
        '# Managed by DeviceGuider Install.ps1. Loads the installed runtime, not the source repositories.'
        '# Content between these markers is replaced on reinstall; keep your own profile code outside it.'
    )
    if (-not ($InstallRoot.Equals($defaultInstallRoot, [StringComparison]::OrdinalIgnoreCase))) { $lines += "`$env:DG_HOME = '$($InstallRoot.Replace("'", "''"))'" }
    $loader = (Join-Path $Runtime 'DeviceGuider.Profile.ps1').Replace("'", "''")
    $lines += "if (Test-Path -LiteralPath '$loader') { . '$loader' }"
    $lines += $BlockEnd
    return ($lines -join [Environment]::NewLine)
}
function Set-ProfileBlockText([string]$Text, [string]$Block) {
    $pattern = '(?ms)^' + [regex]::Escape($BlockStart) + '.*?^' + [regex]::Escape($BlockEnd) + '[^\r\n]*'
    $count = [regex]::Matches($Text, $pattern).Count
    if ($count -gt 1) { throw "Profile '$ProfilePath' contains $count DeviceGuider blocks; remove the duplicates manually and re-run." }
    if ($count -eq 1) { return [regex]::Replace($Text, $pattern, { param($m) $Block }) }
    if ($null -ne $Block -and $Block -ne '') {
        $sep = if ($Text.Length -eq 0) { '' } elseif ($Text.EndsWith("`n")) { [Environment]::NewLine } else { [Environment]::NewLine + [Environment]::NewLine }
        return $Text + $sep + $Block + [Environment]::NewLine
    }
    return $Text
}
function Remove-ProfileBlockText([string]$Text) {
    $pattern = '(?ms)(\r?\n)?^' + [regex]::Escape($BlockStart) + '.*?^' + [regex]::Escape($BlockEnd) + '[^\r\n]*(\r?\n)?'
    [regex]::Replace($Text, $pattern, [Environment]::NewLine).TrimEnd() + $(if ($Text.Trim()) { [Environment]::NewLine } else { '' })
}
function Save-ProfileText([string]$Path, [string]$Text, [bool]$Bom) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($Bom))
}
function Backup-Profile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
    $dest = Join-Path $BackupDir ("profile-$Stamp-" + (Split-Path -Leaf $Path))
    Copy-Item -LiteralPath $Path -Destination $dest
    return $dest
}

# Rollback / Uninstall ------------------------------------------------------------------------
if ($Rollback) {
    if (-not (Test-Path -LiteralPath $Previous)) { throw "No previous runtime to roll back to ($Previous)." }
    if ($PSCmdlet.ShouldProcess($Runtime, "Swap with $Previous")) {
        $tmp = Join-Path $InstallRoot "runtime.swap-$Stamp"
        if (Test-Path -LiteralPath $Runtime) { Move-Item -LiteralPath $Runtime -Destination $tmp }
        Move-Item -LiteralPath $Previous -Destination $Runtime
        if (Test-Path -LiteralPath $tmp) { Move-Item -LiteralPath $tmp -Destination $Previous }
        $v = (Read-Json (Join-Path $Runtime 'manifest.json')).version
        Write-Step "Rolled back: runtime is now v$v (the replaced runtime is in runtime.previous). Open a new shell to load it." Green
    }
    return
}
if ($Uninstall) {
    $p = Read-ProfileText $ProfilePath
    if ($p.Exists -and $p.Text.Contains($BlockStart) -and $PSCmdlet.ShouldProcess($ProfilePath, 'Remove DeviceGuider profile block')) {
        $b = Backup-Profile $ProfilePath
        Save-ProfileText $ProfilePath (Remove-ProfileBlockText $p.Text) $p.Bom
        Write-Step "Removed profile block (backup: $b)" Green
    }
    foreach ($d in $Runtime, $Previous) {
        if ((Test-Path -LiteralPath $d) -and $PSCmdlet.ShouldProcess($d, 'Remove runtime')) { Remove-Item -LiteralPath $d -Recurse -Force }
    }
    Write-Step "Runtime removed. Kept device data in $InstallRoot (device.json, identities, state, archives, backups) and all Claude configuration directories." Yellow
    return
}

# Discover ------------------------------------------------------------------------------------
Write-Step "DeviceGuider installer - source $Source" White
foreach ($item in $RuntimeItems) { if (-not (Test-Path -LiteralPath (Join-Path $Source $item))) { throw "Source is incomplete: missing '$item'. Run Install.ps1 from a complete DeviceGuider checkout." } }
$version = (Get-Content -LiteralPath (Join-Path $Source 'VERSION') -TotalCount 1).Trim()

$existingDevice = if (Test-Path -LiteralPath $DevicePath) { Read-Json $DevicePath } else { $null }
function Get-DeviceValue([string]$Name) {
    if ($existingDevice -and $null -ne $existingDevice.PSObject.Properties[$Name]) { return [string]$existingDevice.$Name }
    return $null
}
$existingRoot = Get-DeviceValue 'workspaceRoot'
$existingConfig = Get-DeviceValue 'configPath'
if (-not $WorkspaceRoot) {
    if ($existingRoot) { $WorkspaceRoot = $existingRoot }
    else { throw 'First installation on this device: specify -WorkspaceRoot (e.g. .\Install.ps1 -ConfigPath <your config folder> -WorkspaceRoot ''C:\Source\Repos'').' }
}
if (-not [System.IO.Path]::IsPathRooted($WorkspaceRoot)) { throw "-WorkspaceRoot must be an absolute path: '$WorkspaceRoot'." }
$WorkspaceRoot = [System.IO.Path]::GetFullPath($WorkspaceRoot)
if ($WorkspaceRoot.Length -gt 3) { $WorkspaceRoot = $WorkspaceRoot.TrimEnd('\', '/') }

# Configuration: your own desired state, kept outside this repository (see examples\config).
if ($ConfigPath) { $ConfigPath = [System.IO.Path]::GetFullPath($ConfigPath, (Get-Location -PSProvider FileSystem).ProviderPath) }
elseif ($existingConfig) { $ConfigPath = $existingConfig }
else { throw "First installation on this device: specify -ConfigPath, the folder holding your workspaces.json and claude.json. Start by copying '$(Join-Path $Source 'examples\config')' into your own (private) configuration repository." }
$ConfigPath = $ConfigPath.TrimEnd('\', '/')
foreach ($f in $RequiredConfig) {
    if (-not (Test-Path -LiteralPath (Join-Path $ConfigPath $f) -PathType Leaf)) { throw "Configuration folder '$ConfigPath' is missing $f." }
}
$secretHits = @(Get-ChildItem -LiteralPath $ConfigPath -Recurse -File -Force -Filter '*.json' | Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' } |
        Select-String -Pattern '"(accessToken|refreshToken|apiKey|oauthAccount)"' -List)
if ($secretHits) {
    throw "Configuration folder '$ConfigPath' appears to contain credentials. DeviceGuider configuration must never hold secrets."
}

$workspaces = @((Read-Json (Join-Path $ConfigPath 'workspaces.json')).workspaces)

# Configuration layers (layers.json): shared workspace definitions maintained elsewhere (for example a
# team's repository), composed into the installed configuration. A section in your own definition
# replaces the layer's section of the same name.
$layers = @()
$layersFile = Join-Path $ConfigPath 'layers.json'
if (Test-Path -LiteralPath $layersFile -PathType Leaf) {
    $lj = Read-Json $layersFile
    if ($null -eq $lj.PSObject.Properties['schemaVersion'] -or $lj.schemaVersion -ne 1) { throw "layers.json: unsupported or missing schemaVersion (expected 1)." }
    foreach ($k in $lj.PSObject.Properties.Name) { if ($k -notin 'schemaVersion', 'description', 'layers') { throw "layers.json: unknown field '$k'." } }
    $taken = @{}
    foreach ($l in @($lj.layers | Where-Object { $null -ne $_ })) {
        foreach ($k in $l.PSObject.Properties.Name) { if ($k -notin 'name', 'path', 'workspaces', 'description') { throw "layers.json: unknown field '$k' in a layer." } }
        $ln = [string]$l.name
        if ($ln -cnotmatch '^[a-z][a-z0-9-]*$') { throw "layers.json: layer name '$ln' must be lowercase letters, digits and '-'." }
        if (-not $l.PSObject.Properties['path'] -or -not $l.path) { throw "layers.json: layer '$ln' needs a 'path'." }
        $lp = [Environment]::ExpandEnvironmentVariables([string]$l.path)
        if ($lp -eq '~' -or $lp -match '^~[\\/]') { $lp = Join-Path $HOME $lp.Substring([Math]::Min(2, $lp.Length)) }
        $lp = [System.IO.Path]::GetFullPath($lp, $ConfigPath).TrimEnd('\', '/')
        if (-not (Test-Path -LiteralPath $lp -PathType Container)) { throw "layers.json: layer '$ln' folder not found: $lp (clone its repository first)." }
        if (@(Get-ChildItem -LiteralPath $lp -Recurse -File -Force -Filter '*.json' | Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' } |
                    Select-String -Pattern '"(accessToken|refreshToken|apiKey|oauthAccount)"' -List)) { throw "Configuration layer '$ln' ($lp) appears to contain credentials. DeviceGuider configuration must never hold secrets." }
        $lws = @($l.workspaces | Where-Object { $_ } | ForEach-Object { [string]$_ })
        if (-not $lws) { throw "layers.json: layer '$ln' lists no 'workspaces'." }
        foreach ($w in $lws) {
            if ($w -notin @($workspaces | ForEach-Object { [string]$_.id })) { throw "layers.json: layer '$ln' workspace '$w' is not in your workspaces.json." }
            if ($taken.ContainsKey($w)) { throw "layers.json: workspace '$w' comes from two layers ('$($taken[$w])' and '$ln')." }
            if (-not (Test-Path -LiteralPath (Join-Path $lp "workspaces\$w.json") -PathType Leaf)) { throw "Configuration layer '$ln' has no workspaces\$w.json ($lp)." }
            $taken[$w] = $ln
        }
        $layers += [pscustomobject]@{ Name = $ln; Path = $lp; Workspaces = $lws }
    }
}
$claudeCfg = Read-Json (Join-Path $ConfigPath 'claude.json')
$rootExists = Test-Path -LiteralPath $WorkspaceRoot -PathType Container
$missingWs = @($workspaces | Where-Object { -not (Test-Path -LiteralPath ([System.IO.Path]::Join($WorkspaceRoot, $_.directory)) -PathType Container) })
$claudeDirs = @($claudeCfg.environments | ForEach-Object { [pscustomobject]@{ Command = $_.command; Path = Expand-UserPath $_.configDirectory } })
foreach ($c in $claudeDirs) {
    if (($c.Path + '\').StartsWith($WorkspaceRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { throw "Claude configuration directory '$($c.Path)' is inside the workspace root; refusing (it would hold credentials)." }
}
$missingClaude = @($claudeDirs | Where-Object { -not (Test-Path -LiteralPath $_.Path) })
$prof = Read-ProfileText $ProfilePath
$block = Get-ProfileBlock
$newProfileText = if ($SkipProfile) { $prof.Text } else { Set-ProfileBlockText $prof.Text $block }
$profileChanges = -not $SkipProfile -and ($newProfileText -ne $prof.Text)
$installedVersion = if (Test-Path -LiteralPath (Join-Path $Runtime 'manifest.json')) { (Read-Json (Join-Path $Runtime 'manifest.json')).version } else { $null }
$legacy = @($claudeCfg.legacy.paths | ForEach-Object { Expand-UserPath $_ } | Where-Object { Test-Path -LiteralPath $_ })

# Plan ----------------------------------------------------------------------------------------
Write-Step ''
Write-Step 'Plan' White
if (-not $rootExists -and -not $CreateMissingWorkspaces) { throw "Workspace root '$WorkspaceRoot' does not exist. Create it, or pass -CreateMissingWorkspaces." }
$plan = [System.Collections.Generic.List[string]]::new()
$plan.Add("Install runtime v$version to $Runtime" + $(if ($installedVersion) { " (replacing v$installedVersion, kept as runtime.previous)" } else { '' }))
$plan.Add("Configuration from $ConfigPath" + $(if ($existingConfig -and $existingConfig -ne $ConfigPath) { " (was $existingConfig)" } else { '' }))
foreach ($l in $layers) { $plan.Add("Configuration layer '$($l.Name)' from $($l.Path): $($l.Workspaces -join ', ')") }
$plan.Add("Device profile $DevicePath : workspaceRoot = $WorkspaceRoot" + $(if ($existingRoot -and $existingRoot -ne $WorkspaceRoot) { " (was $existingRoot)" } else { '' }))
if (-not $rootExists) { $plan.Add("Create workspace root $WorkspaceRoot") }
foreach ($w in $missingWs) {
    if ($CreateMissingWorkspaces) { $plan.Add("Create workspace directory $([System.IO.Path]::Join($WorkspaceRoot, $w.directory))") }
    else { Write-Step "  ! Workspace '$($w.id)' directory missing: $([System.IO.Path]::Join($WorkspaceRoot, $w.directory)) (use -CreateMissingWorkspaces)" Yellow }
}
foreach ($c in $missingClaude) { $plan.Add("Create Claude configuration directory $($c.Path) ($($c.Command))") }
foreach ($c in $claudeDirs | Where-Object { $_ -notin $missingClaude }) { Write-Step "  = Adopt existing $($c.Path) ($($c.Command)) unchanged" DarkGray }
if ($SkipProfile) { Write-Step '  = PowerShell profile integration skipped' DarkGray }
elseif ($profileChanges) { $plan.Add("$(if ($prof.Exists) { 'Update' } else { 'Create' }) PowerShell profile block in $ProfilePath$(if ($prof.Exists) { ' (backup first)' })") }
else { Write-Step "  = PowerShell profile block already current in $ProfilePath" DarkGray }
if ($legacy) { Write-Step "  = Legacy Claude state left untouched: $($legacy -join ', ')" DarkGray }
foreach ($p in $plan) { Write-Step "  + $p" Cyan }

# Apply ---------------------------------------------------------------------------------------
if (-not $PSCmdlet.ShouldProcess($InstallRoot, 'Apply the DeviceGuider installation plan')) { return }
New-Item -ItemType Directory -Path $InstallRoot -Force | Out-Null

# 1. Stage and validate the runtime before it replaces anything.
$staging = Join-Path $InstallRoot "runtime.staging-$Stamp"
New-Item -ItemType Directory -Path $staging | Out-Null
try {
    foreach ($item in $RuntimeItems) { Copy-Item -LiteralPath (Join-Path $Source $item) -Destination $staging -Recurse }
    # The whole configuration folder (your settings plus any assets they reference), minus VCS metadata.
    $stagedConfig = Join-Path $staging 'config'
    New-Item -ItemType Directory -Path $stagedConfig | Out-Null
    foreach ($f in Get-ChildItem -LiteralPath $ConfigPath -Recurse -File -Force | Where-Object { $_.FullName -notmatch '[\\/]\.git([\\/]|$)' }) {
        $rel = [System.IO.Path]::GetRelativePath($ConfigPath, $f.FullName)
        $dest = Join-Path $stagedConfig $rel
        New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
        Copy-Item -LiteralPath $f.FullName -Destination $dest
    }
    # Compose layered workspace definitions: the layer's file, then your own sections on top.
    $composed = @{}
    foreach ($l in $layers) {
        foreach ($w in $l.Workspaces) {
            $layerFile = Join-Path $l.Path "workspaces\$w.json"
            $mine = Join-Path $ConfigPath "workspaces\$w.json"
            $def = Read-Json $layerFile
            if ($null -eq $def.PSObject.Properties['workspace'] -or [string]$def.workspace -ne $w) { throw "Configuration layer '$($l.Name)': workspaces\$w.json must say ""workspace"": ""$w""." }
            $inputs = @($layerFile)
            if (Test-Path -LiteralPath $mine -PathType Leaf) {
                foreach ($p in (Read-Json $mine).PSObject.Properties) { if ($p.Name -ne 'schemaVersion') { $def | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force } }
                $inputs += $mine
            }
            New-Item -ItemType Directory -Path (Join-Path $stagedConfig 'workspaces') -Force | Out-Null
            Write-Json (Join-Path $stagedConfig "workspaces\$w.json") $def
            $composed["config\workspaces\$w.json"] = $inputs
        }
    }
    $files = Get-ChildItem -LiteralPath $staging -Recurse -File | Sort-Object FullName | ForEach-Object {
        $rel = [System.IO.Path]::GetRelativePath($staging, $_.FullName)
        $origin = if ($rel -like 'config\*') { Join-Path $ConfigPath $rel.Substring(7) } else { Join-Path $Source $rel }
        $entry = [ordered]@{ path = $rel; source = $origin; sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
        if ($composed.ContainsKey($rel)) {
            # Composed from several files: drift is judged on each input.
            $entry.source = $composed[$rel][0]
            $entry.inputs = @($composed[$rel] | ForEach-Object { [ordered]@{ path = $_; sha256 = (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash } })
        }
        $entry
    }
    function Get-CommitLabel([string]$Dir) {
        if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) { return $null }
        $c = (git -C $Dir rev-parse --short HEAD 2>$null)
        if ($LASTEXITCODE -ne 0) { return 'uncommitted' }
        $d = [bool](git -C $Dir status --porcelain 2>$null)
        return "$c$(if ($d) { '+dirty' })"
    }
    Write-Json (Join-Path $staging 'manifest.json') ([ordered]@{
            schemaVersion = 1; version = $version; installedAt = (Get-Date).ToString('o')
            sourcePath = $Source; sourceCommit = Get-CommitLabel $Source
            configPath = $ConfigPath; configCommit = Get-CommitLabel $ConfigPath
            layers = @($layers | ForEach-Object { [ordered]@{ name = $_.Name; path = $_.Path; commit = Get-CommitLabel $_.Path; workspaces = @($_.Workspaces) } })
            files = @($files)
        })
    $validate = @'
param($Staging, $Root)
$ErrorActionPreference = 'Stop'
$env:DG_CONFIG_ROOT = $null
foreach ($n in 'DeviceGuider.Core', 'DeviceGuider.Workspaces', 'DeviceGuider.Context', 'DeviceGuider.Claude', 'DeviceGuider.Browser', 'DeviceGuider.Device', 'DeviceGuider.Health', 'DeviceGuider.Map', 'DeviceGuider.Sync') { Import-Module (Join-Path $Staging "modules\$n\$n.psm1") -Force }
$null = Get-DGWorkspace -WorkspaceRoot $Root
$null = Get-DGClaudeConfig
$null = Get-DGWorkspaceDefinition
Test-DGDeviceManifest
'ok'
'@
    $result = & pwsh -NoProfile -NonInteractive -Command ([scriptblock]::Create($validate)) -args $staging, $WorkspaceRoot 2>&1
    if ($LASTEXITCODE -ne 0 -or ($result | Select-Object -Last 1) -ne 'ok') { throw "Staged runtime failed validation; nothing was replaced:`n$($result -join "`n")" }
}
catch {
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    throw
}

# 2. Swap staged runtime into place, keeping the current one for rollback.
if (Test-Path -LiteralPath $Runtime) {
    if (Test-Path -LiteralPath $Previous) { Remove-Item -LiteralPath $Previous -Recurse -Force }
    Move-Item -LiteralPath $Runtime -Destination $Previous
}
Move-Item -LiteralPath $staging -Destination $Runtime
Write-Step "  done: runtime v$version installed" Green

# 3. Device profile (machine-local; unknown fields preserved).
$device = if ($existingDevice) { $existingDevice } else { [pscustomobject]@{} }
$set = { param($n, $v) $device | Add-Member -NotePropertyName $n -NotePropertyValue $v -Force }
& $set 'schemaVersion' 1
& $set 'deviceName' $env:COMPUTERNAME
& $set 'workspaceRoot' $WorkspaceRoot
& $set 'sourcePath' $Source
& $set 'configPath' $ConfigPath
& $set 'installedAt' (Get-Date).ToString('o')
& $set 'profilePath' $(if ($SkipProfile) { $null } else { $ProfilePath })
if ($existingRoot -and $existingRoot -ne $WorkspaceRoot) { & $set 'previousWorkspaceRoot' $existingRoot }
Write-Json $DevicePath $device
Write-Step "  done: device profile $DevicePath" Green

# 4. Directories (create only; never modify existing content).
if (-not $rootExists) { New-Item -ItemType Directory -Path $WorkspaceRoot -Force | Out-Null }
if ($CreateMissingWorkspaces) { foreach ($w in $missingWs) { New-Item -ItemType Directory -Path ([System.IO.Path]::Join($WorkspaceRoot, $w.directory)) -Force | Out-Null; Write-Step "  done: created workspace $($w.id)" Green } }
foreach ($c in $missingClaude) { New-Item -ItemType Directory -Path $c.Path -Force | Out-Null; Write-Step "  done: created $($c.Path)" Green }

# 5. PowerShell profile block.
if ($profileChanges) {
    $backup = Backup-Profile $ProfilePath
    Save-ProfileText $ProfilePath $newProfileText $prof.Bom
    Write-Step "  done: profile block written to $ProfilePath$(if ($backup) { " (backup: $backup)" })" Green
}

# Verify --------------------------------------------------------------------------------------
if ($SkipVerify) { Write-Step 'Verification skipped.' Yellow; return }
Write-Step ''
Write-Step 'Verify' White
$verify = @'
param($InstallRoot, $Loader)
$env:DG_HOME = $InstallRoot
$env:DG_CONFIG_ROOT = $null
. $Loader
$missing = @('dg-status', 'dg-doctor', 'ws-status', 'ws-doctor', 'dg-claude-status', 'dg-claude-enroll', 'dg-claude-provision', 'dg-map', 'ws-leave', 'dg-ws-repos', 'dg-ws-files', 'dg-ws-identity', 'dg-sync') + @((Get-DGWorkspace).Id | ForEach-Object { "ws-$_" }) + @((Get-DGClaudeEnvironment).Command) |
    Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) }
$checks = @(Invoke-DGDoctor -PassThru -SkipIdentity)
foreach ($m in $missing) { $checks += New-DGCheck 'Install' "Command $m" FAIL 'not defined after loading the runtime' }
$checks | ConvertTo-Json -Depth 4 -AsArray
'@
$json = & pwsh -NoProfile -NonInteractive -Command ([scriptblock]::Create($verify)) -args $InstallRoot, (Join-Path $Runtime 'DeviceGuider.Profile.ps1')
$checks = @($json | Out-String | ConvertFrom-Json)
foreach ($c in $checks) {
    $color = @{ OK = 'Green'; INFO = 'Cyan'; WARN = 'Yellow'; FAIL = 'Red' }[$c.Status]
    Write-Host ('  {0,-4} [{1}] {2}{3}' -f $c.Status, $c.Area, $c.Check, $(if ($c.Detail) { " - $($c.Detail)" })) -ForegroundColor $color
}
$failed = @($checks | Where-Object Status -eq 'FAIL')
if ($failed) { throw "Installation verification failed ($($failed.Count) check(s)). Fix the issues above and re-run, or use -Rollback." }
Write-Step ''
Write-Step "DeviceGuider v$version installed. Open a new PowerShell session (or run: . `$PROFILE.CurrentUserAllHosts), then run dg-doctor." Green
