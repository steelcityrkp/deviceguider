#Requires -Version 7.2
<#
    Test helpers: isolated sandboxes (fake home, workspace root, DG_HOME, config) and a compiled
    mock claude.exe. Nothing here may touch the real Claude environments or the real profile.
#>
Set-StrictMode -Version 3.0

$script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$script:SavedEnv = @{}
$script:EnvNames = 'DG_HOME', 'DG_CONFIG_ROOT', 'CLAUDE_CONFIG_DIR', 'MOCK_CLAUDE_LOG', 'MOCK_CLAUDE_EXIT', 'DG_QUIET',
'DG_ALLOW_PROVIDER_ENV', 'DG_ALLOW_CROSS_WORKSPACE', 'DG_ALLOW_UNQUALIFIED_CLAUDE', 'ANTHROPIC_API_KEY', 'CLAUDE_CODE_OAUTH_TOKEN',
'DG_WORKSPACE', 'AZURE_CONFIG_DIR', 'BASECAMP_PROFILE', 'DG_EDGE_USER_DATA_DIR', 'BROWSER', 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM'

function Get-RepoRoot { $script:RepoRoot }

function Get-MockClaude {
    <# Compiles tests/Mock/MockClaude.cs to a real console exe (cached by source hash). #>
    $src = Join-Path $PSScriptRoot 'Mock\MockClaude.cs'
    $hash = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash.Substring(0, 12)
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) "DeviceGuiderTests\mock-$hash"
    $exe = Join-Path $dir 'claude.exe'
    if (Test-Path -LiteralPath $exe) { return $exe }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $winps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path $winps)) { throw 'Windows PowerShell 5.1 is required to compile the mock Claude executable.' }
    $cmd = "Add-Type -TypeDefinition ([IO.File]::ReadAllText('$src')) -OutputAssembly '$exe' -OutputType ConsoleApplication"
    & $winps -NoProfile -NonInteractive -Command $cmd
    if (-not (Test-Path -LiteralPath $exe)) { throw "Failed to compile mock Claude ($exe)." }
    return $exe
}

function New-DGTestSandbox {
    <#
        Creates an isolated environment and points DeviceGuider at it via DG_HOME/DG_CONFIG_ROOT.
        Claude configuration and legacy paths are rewritten to live under the sandbox's fake home.
    #>
    param([string]$WorkspaceRootName = 'Repos', [switch]$NoDevice)
    foreach ($n in $script:EnvNames) { $script:SavedEnv[$n] = if (Test-Path "Env:$n") { (Get-Item "Env:$n").Value } else { $null } }
    foreach ($n in $script:EnvNames) { Remove-Item "Env:$n" -ErrorAction SilentlyContinue }

    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("DeviceGuiderTests\sb-" + [guid]::NewGuid().ToString('N').Substring(0, 10))
    $sb = [ordered]@{
        Root          = $root
        Home          = Join-Path $root 'home'
        WorkspaceRoot = Join-Path $root $WorkspaceRootName
        DGHome        = Join-Path $root 'dghome'
        ConfigRoot    = Join-Path $root 'config'
        EdgeData      = Join-Path $root 'edge-user-data'
        Log           = Join-Path $root 'mock-claude.log'
        Mock          = Get-MockClaude
    }
    foreach ($d in $sb.Home, $sb.WorkspaceRoot, $sb.DGHome, $sb.ConfigRoot, $sb.EdgeData) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    foreach ($w in 'Home', 'Acme', 'Globex') { New-Item -ItemType Directory -Path (Join-Path $sb.WorkspaceRoot $w) | Out-Null }

    # Tests run against the shipped example configuration, which keeps the example valid.
    Copy-Item (Join-Path $script:RepoRoot 'examples\config\workspaces.json') $sb.ConfigRoot
    Copy-Item (Join-Path $script:RepoRoot 'examples\config\assets') $sb.ConfigRoot -Recurse
    # Workspace definitions: Azure login stores are rewritten to live under the sandbox's fake home.
    New-Item -ItemType Directory -Path (Join-Path $sb.ConfigRoot 'workspaces') | Out-Null
    foreach ($f in Get-ChildItem (Join-Path $script:RepoRoot 'examples\config\workspaces') -Filter '*.json') {
        $d = Get-Content $f.FullName -Raw | ConvertFrom-Json
        if ($null -ne $d.PSObject.Properties['azure']) { $d.azure | Add-Member -NotePropertyName configDirectory -NotePropertyValue (Join-Path $sb.Home ".azure-$($d.workspace)") -Force }
        $d | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $sb.ConfigRoot "workspaces\$($f.Name)") -Encoding utf8
    }
    $claude = Get-Content (Join-Path $script:RepoRoot 'examples\config\claude.json') -Raw | ConvertFrom-Json
    foreach ($e in $claude.environments) {
        $e.configDirectory = Join-Path $sb.Home ($e.configDirectory -replace '^~[\\/]', '')
        New-Item -ItemType Directory -Path $e.configDirectory -Force | Out-Null
    }
    $claude.legacy.paths = @($claude.legacy.paths | ForEach-Object { Join-Path $sb.Home ($_ -replace '^~[\\/]', '') })
    # Safety: never let a test configuration reach the real user home.
    foreach ($p in @($claude.environments.configDirectory) + @($claude.legacy.paths)) {
        if (-not $p.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw "Sandbox safety violation: $p" }
    }
    $claude | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $sb.ConfigRoot 'claude.json') -Encoding utf8

    if (-not $NoDevice) {
        @{ schemaVersion = 1; workspaceRoot = $sb.WorkspaceRoot; providers = @{ claude = @{ executable = $sb.Mock }; edge = @{ executable = $sb.Mock } } } |
            ConvertTo-Json -Depth 5 | Set-Content (Join-Path $sb.DGHome 'device.json') -Encoding utf8
    }
    $env:DG_HOME = $sb.DGHome
    $env:DG_CONFIG_ROOT = $sb.ConfigRoot
    $env:DG_EDGE_USER_DATA_DIR = $sb.EdgeData
    $env:MOCK_CLAUDE_LOG = $sb.Log
    $env:DG_QUIET = '1'
    # git reads and writes a sandbox global configuration, never the real ~/.gitconfig.
    $env:GIT_CONFIG_GLOBAL = Join-Path $root 'gitconfig'
    $env:GIT_CONFIG_NOSYSTEM = '1'
    Set-Content -LiteralPath $env:GIT_CONFIG_GLOBAL -Value "[user]`n`tname = Test Person`n[init]`n`tdefaultBranch = main" -Encoding utf8
    $sb.ClaudeDirs = @{}
    foreach ($e in $claude.environments) { $sb.ClaudeDirs[$e.workspace] = $e.configDirectory }
    $sb.LegacyPaths = @($claude.legacy.paths)
    return [pscustomobject]$sb
}

function Remove-DGTestSandbox {
    param($Sandbox)
    foreach ($n in $script:SavedEnv.Keys) { if ($null -eq $script:SavedEnv[$n]) { Remove-Item "Env:$n" -ErrorAction SilentlyContinue } else { Set-Item "Env:$n" $script:SavedEnv[$n] } }
    if ($Sandbox -and (Test-Path -LiteralPath $Sandbox.Root)) {
        # Junctions first, so deletion never follows a link out of the sandbox.
        Get-ChildItem -LiteralPath $Sandbox.Root -Recurse -Force -Directory -ErrorAction SilentlyContinue |
            Where-Object LinkType | Sort-Object { $_.FullName.Length } -Descending |
            ForEach-Object { [System.IO.Directory]::Delete($_.FullName) }
        Remove-Item -LiteralPath $Sandbox.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Set-MockIdentity {
    <# Makes the mock report an authenticated identity for one sandbox Claude configuration directory. #>
    param(
        [Parameter(Mandatory)][string]$ConfigDirectory,
        [string]$OrgId = '11111111-1111-1111-1111-111111111111',
        [string]$OrgName = 'Test Org',
        [string]$SubscriptionType = 'pro',
        [string]$Email = 'person@example.test',
        [string]$ReportedConfigDirectory = $ConfigDirectory,
        [string]$AuthMethod = 'claude.ai'
    )
    [ordered]@{
        loggedIn = $true; authMethod = $AuthMethod; apiProvider = 'firstParty'
        configDirectory = $ReportedConfigDirectory; projectsDirectory = (Join-Path $ReportedConfigDirectory 'projects')
        email = $Email; orgId = $OrgId; orgName = $OrgName; subscriptionType = $SubscriptionType
        storedLoginOrganizationUuid = $OrgId
    } | ConvertTo-Json | Set-Content (Join-Path $ConfigDirectory 'mock-auth.json') -Encoding utf8
}

function Clear-MockIdentity { param([Parameter(Mandatory)][string]$ConfigDirectory) Remove-Item (Join-Path $ConfigDirectory 'mock-auth.json') -ErrorAction SilentlyContinue }

function Get-MockInvocation {
    <# Logged mock invocations; -Work excludes 'auth status' and '--version' probes. #>
    param([Parameter(Mandatory)]$Sandbox, [switch]$Work)
    if (-not (Test-Path -LiteralPath $Sandbox.Log)) { return @() }
    $all = @(Get-Content -LiteralPath $Sandbox.Log -Encoding utf8 | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
    if ($Work) { $all = @($all | Where-Object { -not (@($_.args).Count -ge 2 -and $_.args[0] -eq 'auth' -and $_.args[1] -eq 'status') -and -not (@($_.args).Count -ge 1 -and $_.args[0] -eq '--version') }) }
    return $all
}

function Clear-MockLog { param([Parameter(Mandatory)]$Sandbox) Remove-Item -LiteralPath $Sandbox.Log -ErrorAction SilentlyContinue }

function Import-DGSource {
    <# Imports the source modules globally and defines the session commands. #>
    foreach ($n in 'DeviceGuider.Core', 'DeviceGuider.Workspaces', 'DeviceGuider.Context', 'DeviceGuider.Claude', 'DeviceGuider.Browser', 'DeviceGuider.Device', 'DeviceGuider.Health', 'DeviceGuider.Map', 'DeviceGuider.Sync') {
        Import-Module (Join-Path $script:RepoRoot "modules\$n\$n.psm1") -Global -Force -DisableNameChecking
    }
}

function Add-TestIdentity {
    <# Writes a contract directly (bypasses the interactive flow) for test setup. #>
    param([Parameter(Mandatory)][string]$Workspace, [Parameter(Mandatory)][string]$OrgId, [string]$SubscriptionType = 'pro', [string]$Email = 'person@example.test')
    $path = Join-Path (Join-Path $env:DG_HOME 'identities') 'claude.json'
    $store = if (Test-Path $path) { Get-Content $path -Raw | ConvertFrom-Json } else { [pscustomobject]@{ schemaVersion = 1; contracts = [pscustomobject]@{} } }
    $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Email.ToLowerInvariant()))).ToLowerInvariant()
    $store.contracts | Add-Member -NotePropertyName $Workspace -NotePropertyValue ([pscustomobject]@{ orgId = $OrgId; subscriptionType = $SubscriptionType; authMethod = 'claude.ai'; apiProvider = 'firstParty'; emailSha256 = $hash }) -Force
    New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
    $store | ConvertTo-Json -Depth 5 | Set-Content $path -Encoding utf8
}

Export-ModuleMember -Function *
