<#
.SYNOPSIS
    Sets up DeviceGuider on a freshly installed Windows device, or brings an existing one up to date.

.DESCRIPTION
    Runs in the Windows PowerShell 5.1 that ships with Windows. Every step checks first and only
    does what is missing, so re-running it is safe (for example after a restart an installer asked for).

      1. winget (App Installer) is available.
      2. Installs the installer's prerequisites if missing: PowerShell 7, Git, Claude Code.
      3. Clones the engine and your configuration repository into -ToolsPath (pulls if already there).
         A private configuration repository asks you to sign in to GitHub once, in the browser.
      4. Runs Install.ps1 (-ConfigPath, -WorkspaceRoot, -CreateMissingWorkspaces).
      5. Records -Roles and runs dg-device: the rest of the apps, tools and settings in your
         device manifest. Windows asks once for administrator rights for machine settings.
      6. Runs dg-ws-repos and dg-ws-files: clones the repositories your workspace definitions
         list and writes their workspace files (for example a workspace's root CLAUDE.md).

    -WhatIf only shows what would happen. Standalone: no DeviceGuider modules, ASCII only.

.EXAMPLE
    # On a new device, in Windows PowerShell:
    irm https://raw.githubusercontent.com/<owner>/deviceguider/main/tools/Bootstrap.ps1 -OutFile $env:TEMP\dg-bootstrap.ps1
    powershell -ExecutionPolicy Bypass -File $env:TEMP\dg-bootstrap.ps1 `
        -ConfigRepository https://github.com/<you>/<your-config>.git `
        -WorkspaceRoot C:\Source\Repos -ToolsPath C:\Source\Repos\Personal -Roles dev
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$ConfigRepository,
    [Parameter(Mandatory)][string]$WorkspaceRoot,
    # Where the engine and configuration checkouts go (default: the workspace root).
    [string]$ToolsPath,
    # Roles from your devices.json besides 'base' (for example: dev).
    [string[]]$Roles = @(),
    [string]$EngineRepository = 'https://github.com/steelcityrkp/deviceguider.git',
    # Stop after Install.ps1 (no dg-device, no workspace repositories or files): for example to run dg-health on a device about to be reformatted.
    [switch]$SkipApps
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Write-Step([string]$Text) { Write-Host ''; Write-Host "== $Text" -ForegroundColor White }
function Write-Note([string]$Text, [string]$Color = 'Gray') { Write-Host "   $Text" -ForegroundColor $Color }

function Update-SessionPath {
    $m = [Environment]::GetEnvironmentVariable('Path', 'Machine'); $u = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = ((@($m -split ';') + @($u -split ';') + @($env:Path -split ';')) | Where-Object { $_ } | Select-Object -Unique) -join ';'
    # Native installers (Claude Code) use ~\.local\bin, which a new session would pick up from the user PATH.
    $local = Join-Path $env:USERPROFILE '.local\bin'
    if ((Test-Path -LiteralPath $local) -and ($env:Path -split ';') -notcontains $local) { $env:Path = "$env:Path;$local" }
}

function Test-Command([string]$Name) { [bool](Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue) }

function Get-RepoFolder([string]$Url) {
    $leaf = ($Url.TrimEnd('/') -split '[/\\:]')[-1]
    if ($leaf.EndsWith('.git')) { $leaf = $leaf.Substring(0, $leaf.Length - 4) }
    if (-not $leaf) { throw "Cannot tell a folder name from repository '$Url'." }
    return $leaf
}

function Invoke-Native([string]$File, [string[]]$Arguments, [string]$What) {
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit code $LASTEXITCODE)." }
}

function Install-WingetPackage([string]$Id, [string]$Name, [string]$Command) {
    if (Test-Command $Command) { Write-Note "OK   $Name"; return }
    if (-not $PSCmdlet.ShouldProcess($Name, 'winget install')) { Write-Note "WOULD INSTALL $Name ($Id)" Cyan; return }
    Write-Note "installing $Name..." Cyan
    & winget install --id $Id --exact --source winget --silent --accept-package-agreements --accept-source-agreements --disable-interactivity
    # 0: installed. -1978335189 (0x8A15002B): no applicable upgrade, i.e. already installed.
    if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne -1978335189) { throw "Installing $Name failed (winget exit code $LASTEXITCODE)." }
    Update-SessionPath
    if (-not (Test-Command $Command)) { throw "$Name was installed but '$Command' is not on PATH yet. Open a new Windows PowerShell window and run this script again." }
}

function Sync-Repository([string]$Url, [string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        if (-not (Test-Path -LiteralPath (Join-Path $Path '.git'))) { throw "'$Path' exists but is not a git checkout. Move it away or choose another -ToolsPath." }
        if (-not $PSCmdlet.ShouldProcess($Path, 'git pull --ff-only')) { Write-Note "WOULD UPDATE $Path" Cyan; return }
        $dirty = & git -C $Path status --porcelain
        if ($dirty) { Write-Note "OK   $Path (has local changes: left as it is)" Yellow; return }
        & git -C $Path pull --ff-only --quiet
        if ($LASTEXITCODE -ne 0) { Write-Note "OK   $Path (could not fast-forward: left as it is)" Yellow } else { Write-Note "OK   $Path (up to date)" }
        return
    }
    if (-not $PSCmdlet.ShouldProcess($Path, "git clone $Url")) { Write-Note "WOULD CLONE $Url -> $Path" Cyan; return }
    Write-Note "cloning $Url..." Cyan
    Invoke-Native 'git' @('clone', '--quiet', $Url, $Path) "Cloning $Url"
}

# --- Checks before doing anything
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw 'DeviceGuider bootstrap runs on Windows only.' }
if (-not [System.IO.Path]::IsPathRooted($WorkspaceRoot)) { throw "-WorkspaceRoot must be an absolute path: '$WorkspaceRoot'." }
if (-not $ToolsPath) { $ToolsPath = $WorkspaceRoot }
if (-not [System.IO.Path]::IsPathRooted($ToolsPath)) { throw "-ToolsPath must be an absolute path: '$ToolsPath'." }
$Roles = @($Roles | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$engine = Join-Path $ToolsPath (Get-RepoFolder $EngineRepository)
$config = Join-Path $ToolsPath (Get-RepoFolder $ConfigRepository)
Update-SessionPath

Write-Host 'DeviceGuider bootstrap' -ForegroundColor White
Write-Note "workspace root: $WorkspaceRoot"
Write-Note "engine:         $engine"
Write-Note "configuration:  $config"
Write-Note "roles:          base$(if ($Roles) { ', ' + ($Roles -join ', ') })"

# --- 1. winget
Write-Step '1. winget'
if (-not (Test-Command 'winget')) {
    # On a new Windows 11 device App Installer is present but may not be registered for this user yet.
    if ($PSCmdlet.ShouldProcess('App Installer', 'Register for this user')) {
        try { Add-AppxPackage -RegisterByFamilyName -MainPackage 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -ErrorAction Stop } catch { }
    }
    Update-SessionPath
}
if (-not (Test-Command 'winget')) {
    throw 'winget is not available. Install or update "App Installer" from the Microsoft Store, then run this script again.'
}
Write-Note 'OK   winget'

# --- 2. Prerequisites of the installer
Write-Step '2. PowerShell 7, Git, Claude Code'
Install-WingetPackage 'Microsoft.PowerShell' 'PowerShell 7' 'pwsh'
Install-WingetPackage 'Git.Git' 'Git' 'git'
if (Test-Command 'claude') { Write-Note 'OK   Claude Code' }
elseif (-not $PSCmdlet.ShouldProcess('Claude Code', 'native installer')) { Write-Note 'WOULD INSTALL Claude Code (native installer)' Cyan }
else {
    Write-Note 'installing Claude Code...' Cyan
    Invoke-Native 'pwsh' @('-NoProfile', '-Command', 'irm https://claude.ai/install.ps1 | iex') 'Installing Claude Code'
    Update-SessionPath
    if (-not (Test-Command 'claude')) { throw "Claude Code was installed but 'claude' is not on PATH yet. Open a new Windows PowerShell window and run this script again." }
}

# --- 3. Engine and configuration
Write-Step '3. Engine and configuration repositories'
if (-not (Test-Path -LiteralPath $ToolsPath)) {
    if ($PSCmdlet.ShouldProcess($ToolsPath, 'Create folder')) { New-Item -ItemType Directory -Path $ToolsPath -Force | Out-Null }
}
Sync-Repository $EngineRepository $engine
Sync-Repository $ConfigRepository $config

if ($WhatIfPreference) {
    Write-Step '4. Install DeviceGuider'
    Write-Note "WOULD RUN $engine\Install.ps1 -ConfigPath $config\config -WorkspaceRoot $WorkspaceRoot -CreateMissingWorkspaces" Cyan
    if (-not $SkipApps) {
        Write-Step '5. Apps, tools and settings'
        Write-Note "WOULD RUN dg-device-roles $(if ($Roles) { $Roles -join ',' } else { 'base' }); dg-device" Cyan
        Write-Step '6. Workspace repositories and files'
        Write-Note 'WOULD RUN dg-ws-repos; dg-ws-files; dg-ws-identity -Apply' Cyan
    }
    Write-Host ''
    return
}

# --- 4. DeviceGuider itself
Write-Step '4. Install DeviceGuider'
if (-not (Test-Path -LiteralPath (Join-Path $config 'config'))) { throw "The configuration repository has no 'config' folder: $config" }
Invoke-Native 'pwsh' @('-NoProfile', '-File', (Join-Path $engine 'Install.ps1'), '-ConfigPath', (Join-Path $config 'config'), '-WorkspaceRoot', $WorkspaceRoot, '-CreateMissingWorkspaces') 'Install.ps1'

# --- 5. Device manifest
if (-not $SkipApps) {
    Write-Step '5. Apps, tools and settings (dg-device)'
    $loader = Join-Path $env:LOCALAPPDATA 'DeviceGuider\runtime\DeviceGuider.Profile.ps1'
    $roleList = "@(" + (($Roles | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ',') + ")"
    $command = ". '$($loader -replace "'", "''")'; `$r = $roleList; if (`$r.Count) { Set-DGDeviceRole -Role `$r }; Invoke-DGDeviceProvision"
    Invoke-Native 'pwsh' @('-NoProfile', '-Command', $command) 'dg-device'
}

# --- 6. Workspace content: the repositories and files your workspace definitions list
if (-not $SkipApps) {
    Write-Step '6. Workspace repositories, files and commit identities (dg-ws-repos, dg-ws-files, dg-ws-identity -Apply)'
    $loader = Join-Path $env:LOCALAPPDATA 'DeviceGuider\runtime\DeviceGuider.Profile.ps1'
    $command = ". '$($loader -replace "'", "''")'; Invoke-DGWorkspaceRepository | Format-Table -AutoSize | Out-String -Width 200; Invoke-DGWorkspaceFile | Format-Table -AutoSize | Out-String -Width 200; Set-DGWorkspaceIdentity -Apply | Format-Table Workspace, Email, Source, State -AutoSize | Out-String -Width 200"
    & pwsh -NoProfile -Command $command
    if ($LASTEXITCODE -ne 0) { Write-Note 'Some repositories or files could not be restored; run dg-ws-repos and dg-ws-files in a new window to see why.' Yellow }
}

Write-Step 'Done'
Write-Note 'Next, in a NEW PowerShell 7 window (Windows Terminal):' White
Write-Note '  dg-doctor             what is set up and what is left'
Write-Note '  dg-edge-provision     an Edge profile per workspace'
Write-Note '  claude-<ws>           sign in to each Claude environment, then enroll it (docs\ClaudeEnvironments.md)'
Write-Note '  dg-ws-identity        commit emails per workspace (set in the configuration, or here with -Email)'
Write-Note '  dg-map                every workspace and its logins at a glance'
Write-Note 'Re-run this script any time: it only does what is missing. Restart Windows if an installer asked.'
Write-Host ''
