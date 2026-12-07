#Requires -Version 7.2
<#
    DeviceGuider.Claude
    Claude Code provider: per-workspace configuration directories, launchers,
    identity contracts (enrollment + validation) and legacy-environment retirement.

    Boundaries enforced here are logical workspace boundaries for an honest operator,
    not a security sandbox.
#>
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Core\DeviceGuider.Core.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Workspaces\DeviceGuider.Workspaces.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Context\DeviceGuider.Context.psm1')

#region Configuration

function Get-DGClaudeConfig {
    <# Loads and validates config/claude.json against the workspace registry. #>
    [CmdletBinding()] param()
    $path = Join-Path (Get-DGConfigRoot) 'claude.json'
    $cfg = Read-DGJson -Path $path -Description 'Claude provider configuration'
    if ($cfg.schemaVersion -ne 1) { throw "Claude configuration '$path' has unsupported schemaVersion '$($cfg.schemaVersion)'." }
    $wsIds = @((Get-DGWorkspaceRegistry).workspaces.id)
    $legacyDirs = @($cfg.legacy.paths | ForEach-Object { Expand-DGPath $_ })
    $seenWs = @{}; $seenCmd = @{}; $seenDir = @{}
    foreach ($e in @($cfg.environments)) {
        foreach ($f in 'workspace', 'command', 'configDirectory') {
            if (-not (($null -ne $e.PSObject.Properties[$f])) -or [string]::IsNullOrWhiteSpace($e.$f)) { throw "Claude configuration: an environment is missing '$f'." }
        }
        if ($e.workspace -notin $wsIds) { throw "Claude configuration: environment '$($e.command)' references unknown workspace '$($e.workspace)'." }
        if ($e.command -cnotmatch '^[a-z0-9][a-z0-9-]*$') { throw "Claude configuration: invalid command name '$($e.command)'." }
        if ($e.command -eq 'claude') { throw "Claude configuration: an environment may not use the unqualified 'claude' command." }
        $dir = Expand-DGPath $e.configDirectory
        if ($seenWs.ContainsKey($e.workspace)) { throw "Claude configuration: workspace '$($e.workspace)' has more than one environment." }
        if ($seenCmd.ContainsKey($e.command)) { throw "Claude configuration: duplicate command '$($e.command)'." }
        if ($seenDir.ContainsKey($dir.ToLowerInvariant())) { throw "Claude configuration: configuration directory '$dir' is shared by more than one environment ('$($seenDir[$dir.ToLowerInvariant()])' and '$($e.workspace)'). Each environment keeps its own, even when it shares an identity." }
        foreach ($l in $legacyDirs) { if (Test-DGSamePath $dir $l) { throw "Claude configuration: '$($e.command)' uses the legacy configuration location '$dir'." } }
        $seenWs[$e.workspace] = $true; $seenCmd[$e.command] = $true; $seenDir[$dir.ToLowerInvariant()] = $e.workspace
    }
    Test-DGClaudeIdentityShare -Config $cfg
    if ($null -ne $cfg.PSObject.Properties['provision']) { Test-DGClaudeProvisionDefinition -Config $cfg }
    return $cfg
}

function Get-DGClaudeShareTarget([object]$Environment) {
    <# The workspace an environment shares its identity with ('sharesIdentityWith'), or ''. #>
    if ($null -eq $Environment.PSObject.Properties['sharesIdentityWith'] -or $null -eq $Environment.sharesIdentityWith) { return '' }
    return [string]$Environment.sharesIdentityWith
}

function Test-DGClaudeIdentityShare {
    <#
        Validates 'sharesIdentityWith': it must name another environment's workspace, and that
        environment must not share in turn (no chains, so no cycles either). Shares are one level
        deep: every environment in a share group names the same owner.
    #>
    [CmdletBinding()] param([Parameter(Mandatory)]$Config)
    $envs = @($Config.environments)
    $byWs = @{}; foreach ($e in $envs) { $byWs[[string]$e.workspace] = $e }
    foreach ($e in $envs) {
        if ($null -eq $e.PSObject.Properties['sharesIdentityWith']) { continue }
        $target = $e.sharesIdentityWith
        if ($target -isnot [string] -or [string]::IsNullOrWhiteSpace($target)) { throw "Claude configuration: '$($e.command)' sharesIdentityWith must be a workspace id." }
        if ($target -eq $e.workspace) { throw "Claude configuration: '$($e.command)' cannot share its identity with its own workspace '$target'." }
        if (-not $byWs.ContainsKey($target)) { throw "Claude configuration: '$($e.command)' shares its identity with unknown workspace '$target' (no Claude environment is defined for it)." }
        $next = Get-DGClaudeShareTarget $byWs[$target]
        if ($next) {
            $kind = if ($next -eq $e.workspace) { 'a cycle' } else { 'a chain' }
            throw "Claude configuration: '$($e.command)' shares its identity with '$target', which itself shares with '$next' ($kind). Name the owning workspace directly; shares are one level deep."
        }
    }
}

function Get-DGClaudeEnvironment {
    [CmdletBinding()]
    param([string]$Workspace, $Config = (Get-DGClaudeConfig))
    $all = foreach ($e in @($Config.environments)) {
        $expected = [ordered]@{}
        if (($null -ne $e.PSObject.Properties['expectedIdentity']) -and $e.expectedIdentity) {
            foreach ($p in $e.expectedIdentity.PSObject.Properties) { $expected[$p.Name] = [string]$p.Value }
        }
        [pscustomobject]@{
            PSTypeName       = 'DeviceGuider.ClaudeEnvironment'
            Workspace        = [string]$e.workspace
            Command          = [string]$e.command
            Subscription     = if (($null -ne $e.PSObject.Properties['subscription'])) { [string]$e.subscription } else { '' }
            ConfigDirectory  = Expand-DGPath $e.configDirectory
            ExpectedIdentity = $expected
            SharesIdentityWith = Get-DGClaudeShareTarget $e
        }
    }
    if (-not $Workspace) { return $all }
    $m = $all | Where-Object Workspace -eq $Workspace
    if (-not $m) { throw "No Claude environment is defined for workspace '$Workspace'." }
    return $m
}

function Get-DGClaudeExecutable {
    <#
        Resolves the real Claude Code executable. Never resolves aliases or functions, so the
        legacy gate (a PowerShell function named 'claude') cannot intercept launchers.
        Device override: device.json providers.claude.executable.
    #>
    [CmdletBinding()] param($Config = (Get-DGClaudeConfig))
    $override = $null
    try { $override = Get-DGDeviceSetting -Name 'providers.claude.executable' } catch { }
    if ($override) {
        if (-not (Test-Path -LiteralPath $override -PathType Leaf)) { throw "Claude executable configured in device.json does not exist: $override" }
        return (Resolve-Path -LiteralPath $override).ProviderPath
    }
    $cmd = Get-Command -Name $Config.executable -CommandType Application -ErrorAction SilentlyContinue |
        Sort-Object { if ($_.Source -like '*.exe') { 0 } else { 1 } } | Select-Object -First 1
    if (-not $cmd) { throw "Claude Code executable '$($Config.executable)' was not found on PATH. Install Claude Code, then run dg-doctor." }
    return $cmd.Source
}

#endregion

#region Process environment helpers

function Get-DGGuardedVariable {
    [CmdletBinding()] param($Config = (Get-DGClaudeConfig))
    foreach ($n in @($Config.guardedEnvironmentVariables)) {
        if (-not [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($n, 'Process'))) { $n }
    }
}

#endregion

#region Identity contracts

function Get-DGClaudeIdentityPath { [CmdletBinding()] param() Join-Path (Join-Path (Get-DGInstallRoot) 'identities') 'claude.json' }

function Get-DGClaudeIdentityStore {
    [CmdletBinding()] param()
    $path = Get-DGClaudeIdentityPath
    if (-not (Test-Path -LiteralPath $path)) { return [pscustomobject]@{ schemaVersion = 1; contracts = [pscustomobject]@{} } }
    $store = Read-DGJson -Path $path -Description 'Claude identity contracts'
    if ($store.schemaVersion -ne 1) { throw "Identity store '$path' has unsupported schemaVersion '$($store.schemaVersion)'." }
    return $store
}

function Get-DGClaudeContract {
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Workspace, $Store = (Get-DGClaudeIdentityStore))
    if (($null -ne $Store.contracts.PSObject.Properties[$Workspace])) { return $Store.contracts.$Workspace }
    return $null
}

function Get-DGEmailHash {
    [CmdletBinding()] param([string]$Email)
    if ([string]::IsNullOrWhiteSpace($Email)) { return $null }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Email.Trim().ToLowerInvariant())
    return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

function Get-DGClaudeAuthStatus {
    <#
        Runs '<claude> auth status --json' against the workspace's configuration directory.
        Returns the parsed object, or an object with a parseError. Preserves $LASTEXITCODE.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Workspace, [string]$Executable)
    $envDef = Get-DGClaudeEnvironment -Workspace $Workspace
    if (-not $Executable) { $Executable = Get-DGClaudeExecutable }
    $savedExit = Get-DGLastExitCode
    try {
        $result = Invoke-DGWithEnvironment -Variables @{ CLAUDE_CONFIG_DIR = $envDef.ConfigDirectory } -ScriptBlock {
            $out = & $Executable auth status --json 2>$null
            [pscustomobject]@{ Output = ($out | Out-String); ExitCode = $LASTEXITCODE }
        }
    }
    finally { Set-DGLastExitCode $savedExit }
    try { $parsed = $result.Output | ConvertFrom-Json -ErrorAction Stop }
    catch {
        $text = $result.Output.Trim()
        if ($text.Length -gt 300) { $text = $text.Substring(0, 300) + '...' }
        return [pscustomobject]@{ loggedIn = $false; parseError = "Could not parse 'auth status --json' (exit $($result.ExitCode)): $text" }
    }
    if ($null -eq $parsed) { return [pscustomobject]@{ loggedIn = $false; parseError = "'auth status --json' returned no output (exit $($result.ExitCode))." } }
    return $parsed
}

function Get-DGProp($Object, [string]$Name) {
    if ($null -ne $Object -and ($null -ne $Object.PSObject.Properties[$Name])) { return $Object.$Name }
    return $null
}

function Get-DGClaudeIdentityGroup {
    <#
        The workspaces whose environments share one identity with -Workspace: the owner (the
        workspace that 'sharesIdentityWith' names) and every environment that shares with it.
        A workspace that shares with no one, and that no one shares with, is a group of one.
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Workspace, $Environments = @(Get-DGClaudeEnvironment))
    $self = $Environments | Where-Object Workspace -eq $Workspace
    $owner = if ($self -and $self.SharesIdentityWith) { $self.SharesIdentityWith } else { $Workspace }
    @($owner) + @($Environments | Where-Object SharesIdentityWith -eq $owner | ForEach-Object Workspace) | Select-Object -Unique
}

function Get-DGClaudeShareNote {
    <# 'shares identity with <owner>', 'identity shared with <a>, <b>', or '' (for display). #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Workspace, $Environments = @(Get-DGClaudeEnvironment))
    $self = $Environments | Where-Object Workspace -eq $Workspace
    if ($self -and $self.SharesIdentityWith) { return "shares identity with $($self.SharesIdentityWith)" }
    $sharers = @($Environments | Where-Object SharesIdentityWith -eq $Workspace | ForEach-Object Workspace)
    if ($sharers) { return "identity shared with $($sharers -join ', ')" }
    return ''
}

function Test-DGClaudeIdentity {
    <#
        Validates a workspace's authenticated identity against:
          1. configuration isolation (reported configDirectory),
          2. portable expectations (config/claude.json expectedIdentity),
          3. the device-local enrolled contract (identities/claude.json),
          4. uniqueness against other workspaces' contracts, except within the environment's
             identity share group (sharesIdentityWith), where the owner's contract must match.
        Status: Valid | NotAuthenticated | NotEnrolled | Mismatch | Error
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Workspace, $AuthStatus, [string]$Executable)
    $envDef = Get-DGClaudeEnvironment -Workspace $Workspace
    $group = @(Get-DGClaudeIdentityGroup -Workspace $Workspace)
    $owner = $envDef.SharesIdentityWith
    $problems = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $AuthStatus -and -not (Test-Path -LiteralPath $envDef.ConfigDirectory -PathType Container)) {
        # Do not invoke Claude here: it would create the directory as a side effect.
        $AuthStatus = [pscustomobject]@{ loggedIn = $false }
        $problems.Add("Configuration directory '$($envDef.ConfigDirectory)' does not exist.")
    }
    if ($null -eq $AuthStatus) { $AuthStatus = Get-DGClaudeAuthStatus -Workspace $Workspace -Executable $Executable }
    $result ={ param($s) [pscustomobject]@{ PSTypeName = 'DeviceGuider.ClaudeIdentityResult'; Workspace = $Workspace; Status = $s; Problems = $problems.ToArray(); AuthStatus = $AuthStatus; Contract = $contract; SharesIdentityWith = $owner; ShareNote = (Get-DGClaudeShareNote -Workspace $Workspace) } }
    $contract = $null

    if (Get-DGProp $AuthStatus 'parseError') { $problems.Add($AuthStatus.parseError); return (& $result 'Error') }
    if (-not (Get-DGProp $AuthStatus 'loggedIn')) { $problems.Add('Not logged in.'); return (& $result 'NotAuthenticated') }

    $reportedDir = Get-DGProp $AuthStatus 'configDirectory'
    if (-not $reportedDir) { $problems.Add('auth status did not report configDirectory; cannot verify isolation.') }
    elseif (-not (Test-DGSamePath $reportedDir $envDef.ConfigDirectory)) {
        $problems.Add("configDirectory is '$reportedDir', expected '$($envDef.ConfigDirectory)' (is CLAUDE_CONFIG_DIR overridden in settings?).")
    }
    foreach ($k in $envDef.ExpectedIdentity.Keys) {
        $actual = [string](Get-DGProp $AuthStatus $k)
        if ($actual -ne $envDef.ExpectedIdentity[$k]) { $problems.Add("$k is '$actual', expected '$($envDef.ExpectedIdentity[$k])' (portable definition).") }
    }

    $store = Get-DGClaudeIdentityStore
    $contract = Get-DGClaudeContract -Workspace $Workspace -Store $store
    $orgId = [string](Get-DGProp $AuthStatus 'orgId')
    foreach ($p in $store.contracts.PSObject.Properties) {
        if ($p.Name -ne $Workspace -and $p.Name -notin $group -and $orgId -and $p.Value.orgId -eq $orgId) {
            $problems.Add("orgId $orgId is enrolled for workspace '$($p.Name)', not '$Workspace'. This environment is logged into another workspace's organization.")
        }
    }
    # A shared identity is the owner's identity: the login must match the owner's contract too.
    $ownerContract = $null
    if ($owner) {
        $ownerContract = Get-DGClaudeContract -Workspace $owner -Store $store
        if ($ownerContract) {
            foreach ($k in 'orgId', 'subscriptionType', 'authMethod', 'apiProvider') {
                $expected = [string](Get-DGProp $ownerContract $k)
                $actual = [string](Get-DGProp $AuthStatus $k)
                if ($expected -and $actual -ne $expected) { $problems.Add("$k is '$actual', but '$owner' (whose identity this environment shares) is enrolled with '$expected'.") }
            }
            $ownerHash = Get-DGProp $ownerContract 'emailSha256'
            if ($ownerHash -and (Get-DGEmailHash (Get-DGProp $AuthStatus 'email')) -ne $ownerHash) { $problems.Add("Login email differs from the identity enrolled for '$owner' (shared).") }
        }
    }
    if ($problems.Count) { return (& $result 'Mismatch') }
    if ($owner -and -not $ownerContract) {
        $problems.Add("This environment shares its identity with '$owner', which has no enrolled contract on this device; enroll '$owner' first.")
        return (& $result 'NotEnrolled')
    }
    if (-not $contract) { $problems.Add('No identity contract is enrolled on this device.'); return (& $result 'NotEnrolled') }

    foreach ($k in 'orgId', 'subscriptionType', 'authMethod', 'apiProvider') {
        $expected = [string](Get-DGProp $contract $k)
        $actual = [string](Get-DGProp $AuthStatus $k)
        if ($expected -and $actual -ne $expected) { $problems.Add("$k is '$actual', enrolled contract requires '$expected'.") }
    }
    $hash = Get-DGProp $contract 'emailSha256'
    if ($hash -and (Get-DGEmailHash (Get-DGProp $AuthStatus 'email')) -ne $hash) { $problems.Add('Login email differs from the enrolled identity.') }
    if ($problems.Count) { return (& $result 'Mismatch') }
    return (& $result 'Valid')
}

function Get-DGIdentityRemedy {
    param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)][string]$Command)
    switch ($Result.Status) {
        'NotAuthenticated' { "Log in with '$Command auth login' (choose the correct organization), then verify with 'dg-claude-enroll $($Result.Workspace)'." }
        'NotEnrolled' {
            $owner = Get-DGProp $Result 'SharesIdentityWith'
            if ($owner -and -not (Get-DGClaudeContract -Workspace $owner)) { "Enroll '$owner' first ('dg-claude-enroll $owner'), then 'dg-claude-enroll $($Result.Workspace)'." }
            else { "Verify and enroll the identity: 'dg-claude-enroll $($Result.Workspace)'. Inspect with '$Command auth status'." }
        }
        'Mismatch' { "If logged into the wrong account: '$Command auth logout' then '$Command auth login'. If the account legitimately changed: 'dg-claude-enroll $($Result.Workspace) -Force'." }
        default { "Inspect with '$Command auth status --text' and run 'dg-doctor'." }
    }
}

function Register-DGClaudeIdentity {
    <#
        dg-claude-enroll: records the verified identity of a workspace's Claude environment
        as a device-local contract. Requires operator verification: either -ExpectedOrgId
        (an org id the operator obtained independently) or interactive confirmation.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Workspace,
        [string]$ExpectedOrgId,
        [string]$Confirmation,
        [switch]$Force
    )
    $envDef = Get-DGClaudeEnvironment -Workspace $Workspace
    $exe = Get-DGClaudeExecutable
    $status = Get-DGClaudeAuthStatus -Workspace $Workspace -Executable $exe
    if (Get-DGProp $status 'parseError') { throw $status.parseError }
    if (-not (Get-DGProp $status 'loggedIn')) { throw "Workspace '$Workspace' is not authenticated. Run '$($envDef.Command) auth login' first." }

    Write-Host "Identity reported by $($envDef.Command):" -ForegroundColor White
    foreach ($k in 'configDirectory', 'email', 'orgName', 'orgId', 'subscriptionType', 'authMethod', 'apiProvider') {
        Write-Host ('  {0,-17} {1}' -f $k, (Get-DGProp $status $k))
    }
    if ($envDef.SharesIdentityWith) { Write-Host "  (by configuration, '$Workspace' shares its identity with '$($envDef.SharesIdentityWith)': the login must be the one enrolled for '$($envDef.SharesIdentityWith)'.)" -ForegroundColor DarkCyan }

    # Everything except "not enrolled yet" / "contract differs" must already be clean.
    $check = Test-DGClaudeIdentity -Workspace $Workspace -AuthStatus $status
    $blocking = @($check.Problems | Where-Object { $_ -notmatch 'enrolled contract requires|No identity contract|differs from the enrolled identity' })
    if ($blocking) { throw "Cannot enroll '$Workspace':`n  - $($blocking -join "`n  - ")" }
    if ($check.Status -eq 'Valid' -and -not $Force) { Write-Host "Identity for '$Workspace' is already enrolled and valid." -ForegroundColor Green; return $check }
    if ($check.Contract -and -not $Force) {
        throw "A different identity is already enrolled for '$Workspace':`n  - $($check.Problems -join "`n  - ")`nRe-enroll deliberately with -Force if the account legitimately changed."
    }

    $orgId = [string](Get-DGProp $status 'orgId')
    if (-not $orgId) { throw "auth status did not report an orgId; cannot create a contract." }
    $verifiedBy = $null
    if ($ExpectedOrgId) {
        if ($ExpectedOrgId.Trim() -ne $orgId) { throw "orgId '$orgId' does not match the expected org id '$ExpectedOrgId'. Log out and log into the correct organization." }
        $verifiedBy = 'expected-org-id'
    }
    elseif ($Confirmation) {
        if ($Confirmation -ne $Workspace) { throw "Confirmation '$Confirmation' does not match workspace id '$Workspace'." }
        $verifiedBy = 'operator-confirmation'
    }
    else {
        $answer = Read-Host "Is this the correct $($envDef.Subscription) identity for workspace '$Workspace'? Type '$Workspace' to enroll"
        if ($answer -ne $Workspace) { throw 'Enrollment cancelled; nothing was recorded.' }
        $verifiedBy = 'operator-confirmation'
    }

    if (-not $PSCmdlet.ShouldProcess((Get-DGClaudeIdentityPath), "Enroll Claude identity for '$Workspace' (org $orgId)")) { return }
    $store = Get-DGClaudeIdentityStore
    $contract = [ordered]@{
        orgId            = $orgId
        orgName          = [string](Get-DGProp $status 'orgName')
        subscriptionType = [string](Get-DGProp $status 'subscriptionType')
        authMethod       = [string](Get-DGProp $status 'authMethod')
        apiProvider      = [string](Get-DGProp $status 'apiProvider')
        emailSha256      = Get-DGEmailHash (Get-DGProp $status 'email')
        enrolledAt       = (Get-Date).ToString('o')
        verifiedBy       = $verifiedBy
    }
    $store.contracts | Add-Member -NotePropertyName $Workspace -NotePropertyValue ([pscustomobject]$contract) -Force
    Write-DGJson -Path (Get-DGClaudeIdentityPath) -InputObject $store
    Write-Host "Enrolled identity contract for '$Workspace' ($verifiedBy)." -ForegroundColor Green
    return (Test-DGClaudeIdentity -Workspace $Workspace -AuthStatus $status)
}

function Get-DGClaudeEnvironmentStatus {
    <# dg-claude-status: one row per Claude environment, including identity validation. #>
    [CmdletBinding()] param([switch]$SkipIdentity)
    $exe = $null; try { $exe = Get-DGClaudeExecutable } catch { }
    foreach ($e in Get-DGClaudeEnvironment) {
        $row = [ordered]@{
            PSTypeName = 'DeviceGuider.ClaudeEnvironmentStatus'
            Command = $e.Command; Workspace = $e.Workspace; ConfigDirectory = $e.ConfigDirectory
            Exists = Test-Path -LiteralPath $e.ConfigDirectory -PathType Container
            Identity = 'Skipped'; Org = ''; Plan = ''; Detail = ''
        }
        if (-not $SkipIdentity -and $exe) {
            $r = Test-DGClaudeIdentity -Workspace $e.Workspace -Executable $exe
            $row.Identity = $r.Status
            $row.Org = [string](Get-DGProp $r.AuthStatus 'orgName')
            $row.Plan = [string](Get-DGProp $r.AuthStatus 'subscriptionType')
            $row.Detail = if ($r.Status -eq 'Valid') { $r.ShareNote } else { $r.Problems -join ' ' }
        }
        elseif (-not $exe) { $row.Identity = 'NoExecutable' }
        [pscustomobject]$row
    }
}

#endregion

#region Launcher

function Get-DGArgumentValues {
    <# Values given to an option in either '--opt a b' (until next option) or '--opt=a' form. #>
    param([string[]]$Arguments, [string[]]$Names)
    $values = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $a = $Arguments[$i]
        foreach ($n in $Names) {
            if ($a -eq $n) {
                $j = $i + 1
                while ($j -lt $Arguments.Count -and -not $Arguments[$j].StartsWith('-')) { $values.Add($Arguments[$j]); $j++ }
            }
            elseif ($a.StartsWith("$n=")) { $values.Add($a.Substring($n.Length + 1)) }
        }
    }
    return $values.ToArray()
}

function Stop-DGLaunch {
    param([string]$Command, [string]$Message)
    $global:LASTEXITCODE = 1
    throw "${Command}: $Message"
}

function Invoke-DGClaude {
    <#
        Implementation behind claude-<workspace>. Resolves the workspace and its isolated
        configuration directory, validates the identity contract for work invocations,
        then runs the real Claude executable with arguments forwarded verbatim.
        CLAUDE_CONFIG_DIR and the working directory are restored afterwards.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Workspace,
        [AllowEmptyCollection()][object[]]$Arguments = @(),
        [Parameter(ValueFromPipeline)]$InputObject,
        [switch]$HasPipelineInput
    )
    begin { $pipelineBuffer = [System.Collections.Generic.List[object]]::new() }
    process { if ($HasPipelineInput) { $pipelineBuffer.Add($InputObject) } }
    end {
        $command = "claude-$Workspace"
        try {
            $cfg = Get-DGClaudeConfig
            $envDef = Get-DGClaudeEnvironment -Workspace $Workspace -Config $cfg
            $command = $envDef.Command
            $ws = Get-DGWorkspace -Id $Workspace
            $exe = Get-DGClaudeExecutable -Config $cfg
            # The workspace context: its own Claude, Azure CLI and Basecamp CLI logins (others cleared).
            $contextVars = Get-DGWorkspaceContext -Id $Workspace
            $contextVars.CLAUDE_CONFIG_DIR = $envDef.ConfigDirectory
        }
        catch { Stop-DGLaunch $command $_.Exception.Message }

        [string[]]$argv = @($Arguments | ForEach-Object { [string]$_ })
        $first = if ($argv.Count) { $argv[0] } else { $null }
        $informational = @($argv | Where-Object { $_ -in @($cfg.informationalArguments) }).Count -gt 0
        $recovery = $first -and ($first -in @($cfg.recoveryCommands))
        $kind = if ($recovery) { 'recovery' } elseif ($informational) { 'informational' } else { 'work' }
        $subcommands = if (($null -ne $cfg.PSObject.Properties['subcommands'])) { @($cfg.subcommands) } else { @() }
        $printMode = @($argv | Where-Object { $_ -in '-p', '--print' -or $_ -like '--output-format*' -or $_ -like '--input-format*' }).Count -gt 0
        $interactive = $kind -eq 'work' -and -not $printMode -and -not $HasPipelineInput -and
            -not ($first -and $first -in $subcommands) -and -not [Console]::IsOutputRedirected -and -not $env:DG_QUIET

        # Provider-override environment variables would silently bypass the workspace login.
        $guarded = @(Get-DGGuardedVariable -Config $cfg)
        if ($guarded -and $env:DG_ALLOW_PROVIDER_ENV -ne '1') {
            if ($kind -eq 'work') {
                Stop-DGLaunch $command "Refusing to start: environment variables override Claude authentication/provider selection: $($guarded -join ', '). Remove them from this shell (Remove-Item Env:NAME) or set DG_ALLOW_PROVIDER_ENV=1 to accept the override deliberately."
            }
            Write-Warning "${command}: these environment variables affect Claude authentication: $($guarded -join ', ')"
        }

        if (-not (Test-Path -LiteralPath $ws.Path -PathType Container)) {
            Stop-DGLaunch $command "Workspace '$Workspace' directory does not exist: $($ws.Path). Run ws-doctor."
        }

        # Working directory: stay when already inside this workspace (lexically and physically).
        $location = Get-Location
        $wsReal = Resolve-DGRealPath $ws.Path
        $stay = $false
        if ($location.Provider.Name -eq 'FileSystem') {
            $here = $location.ProviderPath
            $stay = (Test-DGPathWithin -Path $here -Root $ws.Path) -and (Test-DGPathWithin -Path (Resolve-DGRealPath $here) -Root $wsReal)
        }
        $workDir = if ($stay) { $location.ProviderPath } else { $ws.Path }

        # Explicit directory grants must not reach into another workspace.
        if ($kind -eq 'work' -and $env:DG_ALLOW_CROSS_WORKSPACE -ne '1') {
            $others = @(Get-DGWorkspace | Where-Object Id -ne $Workspace)
            foreach ($d in (Get-DGArgumentValues -Arguments $argv -Names '--add-dir')) {
                $full = if ([System.IO.Path]::IsPathRooted($d)) { $d } else { Join-Path $workDir $d }
                $real = Resolve-DGRealPath $full
                foreach ($o in $others) {
                    $oreal = Resolve-DGRealPath $o.Path
                    if ((Test-DGPathWithin -Path $real -Root $oreal) -or (Test-DGPathWithin -Path $oreal -Root $real)) {
                        Stop-DGLaunch $command "--add-dir '$d' resolves to '$real', which includes workspace '$($o.Id)'. Use claude-$($o.Id) for that workspace, or set DG_ALLOW_CROSS_WORKSPACE=1 to permit it deliberately."
                    }
                }
            }
        }

        if (-not (Test-Path -LiteralPath $envDef.ConfigDirectory -PathType Container) -and $kind -eq 'work') {
            Stop-DGLaunch $command "Configuration directory '$($envDef.ConfigDirectory)' does not exist. Run Install.ps1, then '$command auth login'."
        }

        $identity = $null
        if ($kind -eq 'work') {
            $identity = Test-DGClaudeIdentity -Workspace $Workspace -Executable $exe
            if ($identity.Status -ne 'Valid') {
                Stop-DGLaunch $command ("Identity check failed ($($identity.Status)) for workspace '$Workspace':`n  - " + ($identity.Problems -join "`n  - ") + "`n" + (Get-DGIdentityRemedy -Result $identity -Command $command))
            }
        }

        if ($interactive) {
            $org = Get-DGProp $identity.AuthStatus 'orgName'
            Write-Host ("[{0}] {1} ({2}) | {3} | {4} | {5}" -f $command, $ws.Name, $Workspace, $envDef.ConfigDirectory, "$org/$(Get-DGProp $identity.AuthStatus 'subscriptionType')", $workDir) -ForegroundColor DarkCyan
        }

        $pushed = $false
        try {
            if (-not $stay) { Push-Location -LiteralPath $ws.Path -StackName DeviceGuider; $pushed = $true }
            Invoke-DGWithEnvironment -Variables $contextVars -ScriptBlock {
                if ($HasPipelineInput) { $pipelineBuffer | & $exe @argv }
                else { & $exe @argv }
            }
        }
        finally {
            if ($pushed) { Pop-Location -StackName DeviceGuider }
        }
    }
}

function Initialize-DGClaudeCommands {
    <# Creates the global launcher functions and, when enabled, the legacy gate. #>
    [CmdletBinding()] param()
    foreach ($e in Get-DGClaudeEnvironment) {
        $body = [scriptblock]::Create(@"
if (`$MyInvocation.ExpectingInput) { `$input | Invoke-DGClaude -Workspace '$($e.Workspace)' -Arguments `$args -HasPipelineInput }
else { Invoke-DGClaude -Workspace '$($e.Workspace)' -Arguments `$args }
"@)
        Set-Item -Path "function:global:$($e.Command)" -Value $body
    }
    if ((Get-DGClaudeLegacyGate).Enabled) { Set-DGClaudeGateFunction -Enabled $true }
}

#endregion

#region Legacy retirement

function Get-DGClaudeLegacyPath {
    [CmdletBinding()] param($Config = (Get-DGClaudeConfig))
    @($Config.legacy.paths | ForEach-Object { Expand-DGPath $_ })
}

function Get-DGClaudeLegacyGate {
    [CmdletBinding()] param()
    $p = Get-DGStatePath 'claude-legacy-gate.json'
    if (-not (Test-Path -LiteralPath $p)) { return [pscustomobject]@{ Enabled = $false; ChangedAt = $null } }
    $s = Read-DGJson -Path $p -Description 'Legacy gate state'
    [pscustomobject]@{ Enabled = [bool]$s.enabled; ChangedAt = $s.changedAt }
}

function Set-DGClaudeGateFunction {
    param([bool]$Enabled)
    if ($Enabled) {
        $existing = Get-Item -LiteralPath 'function:claude' -ErrorAction SilentlyContinue
        if ($existing -and $existing.ScriptBlock.ToString() -notmatch 'gated by DeviceGuider') {
            Write-Warning "A user-defined 'claude' function exists; the DeviceGuider gate replaces it in this session."
        }
        Set-Item -Path 'function:global:claude' -Value {
            if ($env:DG_ALLOW_UNQUALIFIED_CLAUDE -eq '1') {
                $exe = Get-DGClaudeExecutable
                if ($MyInvocation.ExpectingInput) { $input | & $exe @args } else { & $exe @args }
                return
            }
            # In a workspace shell (ws-<id>), plain claude means that workspace's Claude.
            if ($env:DG_WORKSPACE -and @(Get-DGClaudeEnvironment | Where-Object Workspace -eq $env:DG_WORKSPACE)) {
                if ($MyInvocation.ExpectingInput) { $input | Invoke-DGClaude -Workspace $env:DG_WORKSPACE -Arguments $args -HasPipelineInput }
                else { Invoke-DGClaude -Workspace $env:DG_WORKSPACE -Arguments $args }
                return
            }
            $global:LASTEXITCODE = 1
            $cmds = (Get-DGClaudeEnvironment).Command -join ', '
            throw "Unqualified 'claude' is gated by DeviceGuider: the legacy default environment is retired. Use $cmds. (This PowerShell guard is not a security boundary; set DG_ALLOW_UNQUALIFIED_CLAUDE=1 for a deliberate one-off, or run RetireLegacy.ps1 -Action Ungate.)"
        }
    }
    else {
        # Remove only DeviceGuider's gate, never a user-defined 'claude' function.
        # (A scope-qualified 'function:global:' path does not remove from module scope; the plain path does.)
        $f = Get-Item -LiteralPath 'function:claude' -ErrorAction SilentlyContinue
        if ($f -and $f.ScriptBlock.ToString() -match 'gated by DeviceGuider') { Remove-Item -LiteralPath 'function:claude' }
    }
}

function Enable-DGClaudeLegacyGate {
    [CmdletBinding(SupportsShouldProcess)] param()
    $p = Get-DGStatePath 'claude-legacy-gate.json'
    if ($PSCmdlet.ShouldProcess($p, 'Enable gate for unqualified claude')) {
        Write-DGJson -Path $p -InputObject ([ordered]@{ enabled = $true; changedAt = (Get-Date).ToString('o') })
        Set-DGClaudeGateFunction -Enabled $true
    }
    Get-DGClaudeLegacyGate
}

function Disable-DGClaudeLegacyGate {
    [CmdletBinding(SupportsShouldProcess)] param()
    $p = Get-DGStatePath 'claude-legacy-gate.json'
    if ($PSCmdlet.ShouldProcess($p, 'Disable gate for unqualified claude')) {
        Write-DGJson -Path $p -InputObject ([ordered]@{ enabled = $false; changedAt = (Get-Date).ToString('o') })
        Set-DGClaudeGateFunction -Enabled $false
    }
    Get-DGClaudeLegacyGate
}

function Get-DGClaudeProcess {
    <#
        Running Claude Code processes. Their configuration directory cannot be determined from
        outside the process, so every one is a potential user of the legacy environment.
    #>
    [CmdletBinding()] param()
    $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $byId = @{}; foreach ($p in $all) { $byId[[int]$p.ProcessId] = $p }
    $chain = @{}; $cur = $PID; $guard = 0
    while ($byId.ContainsKey($cur) -and $guard++ -lt 64) { $chain[$cur] = $true; $cur = [int]$byId[$cur].ParentProcessId }
    foreach ($p in $all | Where-Object { $_.Name -ieq 'claude.exe' }) {
        [pscustomobject]@{
            ProcessId          = [int]$p.ProcessId
            ParentProcessId    = [int]$p.ParentProcessId
            Started            = $p.CreationDate
            AncestorOfThisShell = $chain.ContainsKey([int]$p.ProcessId)
            CommandLine        = $p.CommandLine
        }
    }
}

function Get-DGTreeSummary {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]@{ Path = $Path; Exists = $false; Kind = ''; Files = 0; Bytes = 0; LastWrite = $null } }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer) {
        $files = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue)
        $last = ($files | Measure-Object LastWriteTime -Maximum).Maximum
        [pscustomobject]@{ Path = $Path; Exists = $true; Kind = 'Directory'; Files = $files.Count; Bytes = [long]($files | Measure-Object Length -Sum).Sum; LastWrite = $last }
    }
    else { [pscustomobject]@{ Path = $Path; Exists = $true; Kind = 'File'; Files = 1; Bytes = $item.Length; LastWrite = $item.LastWriteTime } }
}

function Get-DGClaudeArchiveRoot { [CmdletBinding()] param() Join-Path (Get-DGInstallRoot) 'archives' }

function Get-DGClaudeLegacyAudit {
    <# Read-only audit of the legacy environment. -IncludeAuthStatus runs 'claude auth status' against it. #>
    [CmdletBinding()] param([switch]$IncludeAuthStatus)
    $cfg = Get-DGClaudeConfig
    $auth = $null
    if ($IncludeAuthStatus) {
        $exe = Get-DGClaudeExecutable -Config $cfg
        $saved = Get-DGLastExitCode
        try {
            $raw = Invoke-DGWithEnvironment -Variables @{ CLAUDE_CONFIG_DIR = $null } -ScriptBlock { & $exe auth status --json 2>$null | Out-String }
            $auth = try { $raw | ConvertFrom-Json } catch { "unparseable: $raw" }
        }
        finally { Set-DGLastExitCode $saved }
    }
    $archiveRoot = Get-DGClaudeArchiveRoot
    $archives = @(if (Test-Path -LiteralPath $archiveRoot) {
            Get-ChildItem -LiteralPath $archiveRoot -Directory -Filter 'claude-legacy-*' | ForEach-Object {
                $m = Join-Path $_.FullName 'manifest.json'
                $man = if (Test-Path $m) { Read-DGJson $m } else { $null }
                [pscustomobject]@{ Path = $_.FullName; Status = if ($man) { $man.status } else { 'no manifest' }; Created = if ($man) { $man.createdAt } else { $null }; Purged = if ($man -and (($null -ne $man.PSObject.Properties['purgedAt']))) { $man.purgedAt } else { $null } }
            }
        })
    [pscustomobject]@{
        PSTypeName = 'DeviceGuider.ClaudeLegacyAudit'
        Paths      = @(Get-DGClaudeLegacyPath -Config $cfg | ForEach-Object { Get-DGTreeSummary $_ })
        Gate       = Get-DGClaudeLegacyGate
        Processes  = @(Get-DGClaudeProcess)
        Archives   = $archives
        AuthStatus = $auth
        SessionConfigDir = $env:CLAUDE_CONFIG_DIR
    }
}

function Get-DGFileHashMap {
    <# Relative path -> sha256 for every file under the legacy paths, keyed by '<leaf>\relative'. #>
    param([string[]]$Paths)
    $map = [ordered]@{}
    foreach ($p in $Paths) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $leaf = Split-Path -Leaf $p
        $item = Get-Item -LiteralPath $p -Force
        $files = if ($item.PSIsContainer) { Get-ChildItem -LiteralPath $p -Recurse -File -Force -ErrorAction SilentlyContinue } else { @($item) }
        foreach ($f in $files) {
            $rel = if ($item.PSIsContainer) { Join-Path $leaf ([System.IO.Path]::GetRelativePath($p, $f.FullName)) } else { $leaf }
            try { $map[$rel] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256 -ErrorAction Stop).Hash }
            catch { $map[$rel] = "UNREADABLE: $($_.Exception.Message)" }
        }
    }
    return $map
}

function New-DGClaudeLegacyArchive {
    <# Copies (never moves) the legacy state into a verified, timestamped archive. #>
    [CmdletBinding(SupportsShouldProcess)] param([string]$Destination)
    $paths = @(Get-DGClaudeLegacyPath | Where-Object { Test-Path -LiteralPath $_ })
    if (-not $paths) { throw 'No legacy Claude state exists; nothing to archive.' }
    if (-not $Destination) { $Destination = Join-Path (Get-DGClaudeArchiveRoot) ('claude-legacy-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
    if (Test-Path -LiteralPath $Destination) { throw "Archive destination already exists: $Destination" }
    if (-not $PSCmdlet.ShouldProcess($Destination, "Archive legacy Claude state ($($paths -join ', '))")) { return }

    $procs = @(Get-DGClaudeProcess)
    $payload = Join-Path $Destination 'payload'
    New-Item -ItemType Directory -Path $payload -Force | Out-Null
    $errors = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $paths) {
        $leaf = Split-Path -Leaf $p
        $item = Get-Item -LiteralPath $p -Force
        if (-not $item.PSIsContainer) { Copy-Item -LiteralPath $p -Destination (Join-Path $payload $leaf); continue }
        foreach ($d in @($item) + @(Get-ChildItem -LiteralPath $p -Recurse -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($d.LinkType) { $errors.Add("Skipped link: $($d.FullName)"); continue }
            $rel = [System.IO.Path]::GetRelativePath($p, $d.FullName)
            New-Item -ItemType Directory -Path (Join-Path (Join-Path $payload $leaf) $rel) -Force | Out-Null
        }
        foreach ($f in Get-ChildItem -LiteralPath $p -Recurse -File -Force -ErrorAction SilentlyContinue) {
            $rel = [System.IO.Path]::GetRelativePath($p, $f.FullName)
            try { [System.IO.File]::Copy($f.FullName, (Join-Path (Join-Path $payload $leaf) $rel), $false) }
            catch { $errors.Add("Copy failed: $($f.FullName): $($_.Exception.Message)") }
        }
    }
    $sourceHashes = Get-DGFileHashMap -Paths $paths
    $archivePaths = @($paths | ForEach-Object { Join-Path $payload (Split-Path -Leaf $_) })
    $archiveHashes = Get-DGFileHashMap -Paths $archivePaths
    foreach ($k in $sourceHashes.Keys) {
        if (-not $archiveHashes.Contains($k)) { $errors.Add("Missing in archive: $k") }
        elseif ($archiveHashes[$k] -ne $sourceHashes[$k]) { $errors.Add("Changed during archiving: $k") }
    }
    $manifest = [ordered]@{
        schemaVersion = 1
        kind          = 'claude-legacy-archive'
        createdAt     = (Get-Date).ToString('o')
        device        = $env:COMPUTERNAME
        sensitivity   = 'Contains Claude credentials and session history. Local only; never commit, sync or share.'
        sources       = $paths
        status        = if ($errors.Count) { 'inconsistent' } else { 'verified' }
        issues        = $errors.ToArray()
        runningClaudeProcesses = $procs.Count
        files         = $archiveHashes
    }
    Write-DGJson -Path (Join-Path $Destination 'manifest.json') -InputObject $manifest
    if ($errors.Count) { Write-Warning "Archive created with $($errors.Count) issue(s); see $Destination\manifest.json. Close legacy Claude sessions and archive again before purging." }
    [pscustomobject]@{ Path = $Destination; Status = $manifest.status; Files = $archiveHashes.Count; Issues = $errors.ToArray(); RunningClaudeProcesses = $procs.Count }
}

function Test-DGClaudeLegacyArchive {
    <# Re-verifies an archive's payload against its manifest. #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Path)
    $mPath = Join-Path $Path 'manifest.json'
    $m = Read-DGJson -Path $mPath -Description 'Archive manifest'
    $payload = Join-Path $Path 'payload'
    $current = Get-DGFileHashMap -Paths @($m.sources | ForEach-Object { Join-Path $payload (Split-Path -Leaf $_) })
    $problems = [System.Collections.Generic.List[string]]::new()
    if ($m.status -ne 'verified') { $problems.Add("Archive status is '$($m.status)'.") }
    foreach ($p in $m.files.PSObject.Properties) {
        if (-not $current.Contains($p.Name)) { $problems.Add("Missing: $($p.Name)") }
        elseif ($current[$p.Name] -ne $p.Value) { $problems.Add("Hash mismatch: $($p.Name)") }
    }
    [pscustomobject]@{ Path = $Path; Valid = ($problems.Count -eq 0); Problems = $problems.ToArray(); Manifest = $m }
}

function Remove-DGClaudeLegacyState {
    <#
        Purge: deletes the live legacy state. Refuses unless the gate is enabled, the given
        archive verifies AND covers every current legacy file byte-for-byte, no Claude process
        is running (unless -IgnoreRunningProcesses), and the operator types PURGE.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([Parameter(Mandatory)][string]$Archive, [string]$Confirmation, [switch]$IgnoreRunningProcesses)
    if (-not (Get-DGClaudeLegacyGate).Enabled) { throw 'Enable the legacy gate first (RetireLegacy.ps1 -Action Gate) so PowerShell cannot recreate the legacy state.' }
    $check = Test-DGClaudeLegacyArchive -Path $Archive
    if (-not $check.Valid) { throw "Archive '$Archive' is not valid:`n  - $($check.Problems -join "`n  - ")" }
    $paths = @(Get-DGClaudeLegacyPath | Where-Object { Test-Path -LiteralPath $_ })
    if (-not $paths) { Write-Host 'No legacy Claude state remains; nothing to purge.'; return }
    $live = Get-DGFileHashMap -Paths $paths
    $archived = $check.Manifest.files
    $uncovered = @($live.Keys | Where-Object { -not (($null -ne $archived.PSObject.Properties[$_])) -or $archived.$_ -ne $live[$_] })
    if ($uncovered) { throw "Legacy state changed after the archive was made ($($uncovered.Count) file(s), e.g. $($uncovered[0])). Archive again, then purge with the new archive." }
    $procs = @(Get-DGClaudeProcess)
    if ($procs -and -not $IgnoreRunningProcesses) {
        throw "$($procs.Count) Claude process(es) are running (PIDs $($procs.ProcessId -join ', ')). Close all Claude sessions and run the purge from a plain terminal, or pass -IgnoreRunningProcesses if you are certain none use the legacy environment."
    }
    if (-not $Confirmation) { $Confirmation = Read-Host "This permanently deletes $($paths -join ', '). Type PURGE to continue" }
    if ($Confirmation -cne 'PURGE') { throw 'Purge cancelled; nothing was deleted.' }
    foreach ($p in $paths) {
        if ($PSCmdlet.ShouldProcess($p, 'Delete legacy Claude state')) { Remove-Item -LiteralPath $p -Recurse -Force }
    }
    if (-not $WhatIfPreference) {
        $m = Read-DGJson (Join-Path $Archive 'manifest.json')
        $m | Add-Member -NotePropertyName purgedAt -NotePropertyValue (Get-Date).ToString('o') -Force
        Write-DGJson -Path (Join-Path $Archive 'manifest.json') -InputObject $m
    }
    [pscustomobject]@{ Purged = $paths; Archive = $Archive }
}

function Restore-DGClaudeLegacyArchive {
    <# Copies an archive's payload back to the legacy locations. Never overwrites existing state. #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Mandatory)][string]$Archive)
    $check = Test-DGClaudeLegacyArchive -Path $Archive
    if (-not $check.Valid) { throw "Archive '$Archive' is not valid:`n  - $($check.Problems -join "`n  - ")" }
    $targets = @($check.Manifest.sources)
    $existing = @($targets | Where-Object { Test-Path -LiteralPath $_ })
    if ($existing) { throw "Refusing to overwrite existing legacy state: $($existing -join ', '). Archive and remove it first." }
    foreach ($t in $targets) {
        $src = Join-Path (Join-Path $Archive 'payload') (Split-Path -Leaf $t)
        if ($PSCmdlet.ShouldProcess($t, "Restore from $src")) { Copy-Item -LiteralPath $src -Destination $t -Recurse }
    }
    [pscustomobject]@{ Restored = $targets; Archive = $Archive }
}

#endregion

#region Settings provisioning
<#
    claude.json may carry a 'provision' list. Each item merges top-level keys into the
    settings.json of the environments it names ("*" = all). String values may reference
    {assets} (the installed configuration's assets folder) and {configDirectory} (the
    environment's configuration directory), both expanded with forward slashes.

    Ownership: DeviceGuider records each key it applied (state\..\claude\provisioned.json).
    It adds missing keys, updates keys still holding its last-applied value, and removes keys it
    applied once they leave the configuration. A value changed outside DeviceGuider is a conflict:
    reported, never overwritten unless -Force (settings.json is backed up first). settings.json is
    edited as a JSON document, so every other key keeps its exact text and order.
#>

$script:DGJsonWriteOptions = [System.Text.Json.JsonSerializerOptions]::new()
$script:DGJsonWriteOptions.WriteIndented = $true
$script:DGJsonWriteOptions.Encoder = [System.Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
$script:DGJsonReadOptions = [System.Text.Json.JsonDocumentOptions]::new()
$script:DGJsonReadOptions.CommentHandling = [System.Text.Json.JsonCommentHandling]::Skip
$script:DGJsonReadOptions.AllowTrailingCommas = $true

# Settings that carry or control credentials and logins: never provisioned from configuration.
$script:DGForbiddenSettings = 'apiKeyHelper', 'awsAuthRefresh', 'awsCredentialExport', 'gcpAuthRefresh', 'forceLoginMethod', 'forceLoginOrgUUID', 'otelHeadersHelper'
$script:DGChangeActions = 'Add', 'Update', 'Remove', 'Release'

Update-TypeData -TypeName 'DeviceGuider.ClaudeProvisionStep' -DefaultDisplayPropertySet Command, Setting, Item, Action, Detail -Force
Update-TypeData -TypeName 'DeviceGuider.ClaudeProvisionResult' -DefaultDisplayPropertySet Command, Setting, Item, Action, Result, Detail -Force

function Read-DGJsonNode {
    <# Parses a JSON object file into a mutable JsonObject (exact values, key order kept). $null when absent. #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $text = [System.IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($text)) { return , ([System.Text.Json.Nodes.JsonObject]::new()) }
    $node = [System.Text.Json.Nodes.JsonNode]::Parse($text, $null, $script:DGJsonReadOptions)
    if ($node -isnot [System.Text.Json.Nodes.JsonObject]) { throw "$Path does not contain a JSON object." }
    return , $node
}

function ConvertTo-DGCanonicalJson {
    <# Order-independent JSON text of a node, for comparing values. #>
    param($Node)
    if ($null -eq $Node) { return 'null' }
    if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
        $keys = [string[]]@(foreach ($kv in $Node) { $kv.Key })
        [Array]::Sort($keys, [StringComparer]::Ordinal)
        $parts = foreach ($k in $keys) { [System.Text.Json.Nodes.JsonValue]::Create($k).ToJsonString() + ':' + (ConvertTo-DGCanonicalJson $Node[$k]) }
        return '{' + (@($parts) -join ',') + '}'
    }
    if ($Node -is [System.Text.Json.Nodes.JsonArray]) {
        $parts = foreach ($v in $Node) { ConvertTo-DGCanonicalJson $v }
        return '[' + (@($parts) -join ',') + ']'
    }
    return $Node.ToJsonString()
}

function Test-DGClaudeProvisionDefinition {
    <# Validates claude.json 'provision' (structure, targets, forbidden keys, assets). Throws on the first problem. #>
    [CmdletBinding()] param([Parameter(Mandatory)]$Config)
    $p = $Config.provision
    if ($null -eq $p) { return }
    if ($p -isnot [array]) { throw "Claude configuration: 'provision' must be a list." }
    $wsIds = @($Config.environments | ForEach-Object { [string]$_.workspace })
    $guarded = @(if ($null -ne $Config.PSObject.Properties['guardedEnvironmentVariables']) { $Config.guardedEnvironmentVariables })
    $assetsRoot = Join-Path (Get-DGConfigRoot) 'assets'
    $ids = @{}; $claimed = @{}
    foreach ($it in $p) {
        if ($it -isnot [pscustomobject]) { throw "Claude configuration: each 'provision' item must be an object." }
        $id = if ($null -ne $it.PSObject.Properties['id']) { [string]$it.id } else { '' }
        if ($id -cnotmatch '^[a-z0-9][a-z0-9-]*$') { throw "Claude configuration: provision item id '$id' is missing or invalid (lowercase letters, digits, '-')." }
        if ($ids.ContainsKey($id)) { throw "Claude configuration: duplicate provision item '$id'." }
        $ids[$id] = $true
        $what = "provision item '$id'"
        if ($null -eq $it.PSObject.Properties['environments']) { throw "Claude configuration: $what has no 'environments' (`"*`" or a list of workspace ids)." }
        $targets = if ($it.environments -is [string] -and $it.environments -eq '*') { $wsIds }
        elseif ($it.environments -is [array] -and @($it.environments).Count -gt 0) { @($it.environments | ForEach-Object { [string]$_ }) }
        else { throw "Claude configuration: $what 'environments' must be `"*`" or a non-empty list of workspace ids." }
        foreach ($t in $targets) { if ($t -notin $wsIds) { throw "Claude configuration: $what targets '$t', which has no Claude environment." } }
        if ($null -eq $it.PSObject.Properties['settings'] -or $it.settings -isnot [pscustomobject] -or @($it.settings.PSObject.Properties).Count -eq 0) {
            throw "Claude configuration: $what needs a non-empty 'settings' object."
        }
        foreach ($s in $it.settings.PSObject.Properties) {
            if ($s.Name -in $script:DGForbiddenSettings) { throw "Claude configuration: $what may not set '$($s.Name)' (credential and login settings are never provisioned)." }
            if ($null -eq $s.Value) { throw "Claude configuration: $what sets '$($s.Name)' to null; remove the key from the item instead." }
            if ($s.Name -eq 'env' -and $s.Value -is [pscustomobject]) {
                foreach ($v in $s.Value.PSObject.Properties.Name) { if ($v -in $guarded) { throw "Claude configuration: $what may not set guarded variable '$v' in 'env'." } }
            }
            foreach ($t in $targets) {
                $k = "$t|$($s.Name)"
                if ($claimed.ContainsKey($k)) { throw "Claude configuration: '$($s.Name)' for '$t' is set by both '$($claimed[$k])' and '$id'." }
                $claimed[$k] = $id
            }
        }
        $json = $it.settings | ConvertTo-Json -Depth 32 -Compress
        foreach ($m in [regex]::Matches($json, '\{assets\}/([^"''\s\\]+)')) {
            $rel = $m.Groups[1].Value
            if ($rel -split '/' -contains '..') { throw "Claude configuration: $what references '{assets}/$rel', which leaves the assets folder." }
            if (-not (Test-Path -LiteralPath ([System.IO.Path]::Join($assetsRoot, $rel)) -PathType Leaf)) { throw "Claude configuration: $what references '{assets}/$rel', which is not in '$assetsRoot'." }
        }
    }
}

function Get-DGClaudeProvisionItem {
    <# The provision items expanded per environment: one row per (workspace, setting). #>
    [CmdletBinding()] param($Config = (Get-DGClaudeConfig))
    if ($null -eq $Config.PSObject.Properties['provision'] -or $null -eq $Config.provision) { return }
    $raw = [System.Text.Json.Nodes.JsonNode]::Parse([System.IO.File]::ReadAllText((Join-Path (Get-DGConfigRoot) 'claude.json')), $null, $script:DGJsonReadOptions)
    $nodes = $raw['provision']
    $envs = @(Get-DGClaudeEnvironment -Config $Config)
    $assets = (Join-Path (Get-DGConfigRoot) 'assets').Replace('\', '/')
    $items = @($Config.provision)
    for ($i = 0; $i -lt $items.Count; $i++) {
        $it = $items[$i]
        $targets = if ($it.environments -is [string]) { @($envs.Workspace) } else { @($it.environments) }
        $text = $nodes[$i]['settings'].ToJsonString()
        foreach ($e in $envs | Where-Object { $_.Workspace -in $targets }) {
            $expanded = $text.Replace('{assets}', $assets).Replace('{configDirectory}', $e.ConfigDirectory.Replace('\', '/'))
            $settings = [System.Text.Json.Nodes.JsonNode]::Parse($expanded)
            foreach ($kv in $settings) {
                [pscustomobject]@{
                    Workspace = $e.Workspace; Command = $e.Command; ConfigDirectory = $e.ConfigDirectory
                    Item = [string]$it.id; Setting = $kv.Key
                    DesiredText = $kv.Value.ToJsonString(); Desired = ConvertTo-DGCanonicalJson $kv.Value
                }
            }
        }
    }
}

function Get-DGClaudeProvisionStatePath { [CmdletBinding()] param() Join-Path (Join-Path (Get-DGInstallRoot) 'claude') 'provisioned.json' }

function Get-DGClaudeProvisionState {
    [CmdletBinding()] param()
    $path = Get-DGClaudeProvisionStatePath
    if (Test-Path -LiteralPath $path) {
        $s = Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
        if ($s -and $s.ContainsKey('environments') -and $s.environments -is [hashtable]) { return $s }
    }
    return @{ schemaVersion = 1; environments = @{} }
}

function Get-DGClaudeProvisionPlan {
    <#
        Discover + Plan: compares each provisioned setting with the environment's settings.json and
        what DeviceGuider last applied. Actions: InSync, Add, Update, Remove, Release (forget a key
        that left the configuration but was changed by hand), Conflict, Blocked.
    #>
    [CmdletBinding()] param([string]$Workspace, $Config = (Get-DGClaudeConfig))
    $desired = @(Get-DGClaudeProvisionItem -Config $Config)
    $state = Get-DGClaudeProvisionState
    $envs = @(Get-DGClaudeEnvironment -Config $Config)
    if ($Workspace) { $envs = @($envs | Where-Object Workspace -eq $Workspace); if (-not $envs) { throw "No Claude environment is defined for workspace '$Workspace'." } }
    foreach ($e in $envs) {
        $want = @($desired | Where-Object Workspace -eq $e.Workspace)
        $applied = if ($state.environments.ContainsKey($e.Workspace)) { $state.environments[$e.Workspace] } else { @{} }
        if (-not $want -and $applied.Count -eq 0) { continue }
        $path = Join-Path $e.ConfigDirectory 'settings.json'
        $step = {
            param($Setting, $Item, $Action, $Detail, $DesiredText, $Desired, $Current, $Applied)
            [pscustomobject]@{
                PSTypeName = 'DeviceGuider.ClaudeProvisionStep'
                Workspace = $e.Workspace; Command = $e.Command; Setting = $Setting; Item = $Item; Action = $Action; Detail = $Detail
                SettingsPath = $path; DesiredText = $DesiredText; Desired = $Desired; Current = $Current; Applied = $Applied
            }
        }
        $doc = $null; $problem = $null
        if (-not (Test-Path -LiteralPath $e.ConfigDirectory -PathType Container)) { $problem = "configuration directory missing: $($e.ConfigDirectory)" }
        else { try { $doc = Read-DGJsonNode -Path $path } catch { $problem = "settings.json is not valid JSON ($($_.Exception.Message))" } }
        if ($problem) {
            foreach ($w in $want) { & $step $w.Setting $w.Item 'Blocked' $problem $w.DesiredText $w.Desired $null $null }
            continue
        }
        $current = @{}
        if ($doc) { foreach ($kv in $doc) { $current[$kv.Key] = ConvertTo-DGCanonicalJson $kv.Value } }
        foreach ($w in $want) {
            $cur = if ($current.ContainsKey($w.Setting)) { $current[$w.Setting] } else { $null }
            $last = if ($applied.ContainsKey($w.Setting)) { [string]$applied[$w.Setting].value } else { $null }
            $r = if ($cur -ceq $w.Desired) { 'InSync', '' }
            elseif ($null -eq $cur -and $null -eq $last) { 'Add', 'not set' }
            elseif ($null -eq $cur) { 'Conflict', 'removed from settings.json after DeviceGuider applied it' }
            elseif ($null -ne $last -and $cur -ceq $last) { 'Update', 'configuration changed' }
            else { 'Conflict', 'settings.json holds a different value (changed outside DeviceGuider)' }
            & $step $w.Setting $w.Item $r[0] $r[1] $w.DesiredText $w.Desired $cur $last
        }
        $wantKeys = @(foreach ($w in $want) { $w.Setting })
        foreach ($k in @($applied.Keys | Where-Object { $_ -notin $wantKeys } | Sort-Object)) {
            $cur = if ($current.ContainsKey($k)) { $current[$k] } else { $null }
            $last = [string]$applied[$k].value
            $r = if ($null -ne $cur -and $cur -ceq $last) { 'Remove', 'no longer in configuration' }
            elseif ($null -eq $cur) { 'Release', 'no longer in configuration; already absent' }
            else { 'Release', 'no longer in configuration; changed outside DeviceGuider, left as is' }
            & $step $k ([string]$applied[$k].item) $r[0] $r[1] $null $null $cur $last
        }
    }
}

function Invoke-DGClaudeProvision {
    <#
        dg-claude-provision: applies the provisioned settings to each Claude environment's settings.json
        (Discover, Plan, Apply, Verify). Conflicts are skipped unless -Force; settings.json is backed up
        to <InstallRoot>\backups\claude before every change. -WhatIf shows the plan only.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Workspace, [switch]$Force)
    $cfg = Get-DGClaudeConfig
    $plan = @(Get-DGClaudeProvisionPlan -Workspace $Workspace -Config $cfg)
    if (-not $plan) { Write-Host "Nothing to provision: claude.json has no 'provision' items$(if ($Workspace) { " for '$Workspace'" })." -ForegroundColor DarkGray; return }
    $state = Get-DGClaudeProvisionState
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $now = (Get-Date).ToString('o')
    $results = [System.Collections.Generic.List[object]]::new()
    $result = { param($s, $r, $d) $results.Add([pscustomobject]@{ PSTypeName = 'DeviceGuider.ClaudeProvisionResult'; Workspace = $s.Workspace; Command = $s.Command; Setting = $s.Setting; Item = $s.Item; Action = $s.Action; Result = $r; Detail = $(if ($d) { $d } else { $s.Detail }) }) }
    $stateChanged = $false
    foreach ($g in $plan | Group-Object Workspace) {
        $ws = $g.Name; $steps = @($g.Group)
        if (-not $state.environments.ContainsKey($ws)) { $state.environments[$ws] = @{} }
        $wsState = $state.environments[$ws]
        $write = @($steps | Where-Object { $_.Action -in 'Add', 'Update', 'Remove' -or ($_.Action -eq 'Conflict' -and $Force) })
        $path = $steps[0].SettingsPath
        $doWrite = $write.Count -gt 0 -and $PSCmdlet.ShouldProcess($path, "Apply $($write.Count) setting change(s) for $($steps[0].Command): $(($write.Setting) -join ', ')")
        if ($doWrite) {
            $doc = Read-DGJsonNode -Path $path
            if ($null -eq $doc) { $doc = [System.Text.Json.Nodes.JsonObject]::new() }
            else {
                $backup = Join-Path (Join-Path (Get-DGInstallRoot) 'backups\claude') "$ws-settings-$stamp.json"
                New-Item -ItemType Directory -Path (Split-Path -Parent $backup) -Force | Out-Null
                Copy-Item -LiteralPath $path -Destination $backup -Force
            }
            foreach ($s in $write) {
                if ($s.Action -eq 'Remove') { [void]$doc.Remove($s.Setting) }
                else { $doc[$s.Setting] = [System.Text.Json.Nodes.JsonNode]::Parse($s.DesiredText) }
            }
            $tmp = "$path.tmp-$PID"
            [System.IO.File]::WriteAllText($tmp, $doc.ToJsonString($script:DGJsonWriteOptions) + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
            Move-Item -LiteralPath $tmp -Destination $path -Force
        }
        $record = -not $WhatIfPreference
        foreach ($s in $steps) {
            $changes = $s -in $write
            switch ($s.Action) {
                'Blocked' { & $result $s 'Blocked' $null }
                'InSync' {
                    if ($record -and $s.Applied -cne $s.Desired) { $wsState[$s.Setting] = @{ item = $s.Item; value = $s.Desired; appliedAt = $now }; $stateChanged = $true }
                    & $result $s 'InSync' $null
                }
                'Release' {
                    if ($record) { [void]$wsState.Remove($s.Setting); $stateChanged = $true; & $result $s 'Released' $null } else { & $result $s 'WhatIf' $null }
                }
                'Conflict' { if (-not $Force) { & $result $s 'Skipped' "$($s.Detail); review it, or re-run with -Force to overwrite (a backup is kept)" } }
            }
            if ($changes) {
                if (-not $doWrite) { & $result $s 'WhatIf' $null; continue }
                if ($s.Action -eq 'Remove') { [void]$wsState.Remove($s.Setting) } else { $wsState[$s.Setting] = @{ item = $s.Item; value = $s.Desired; appliedAt = $now } }
                $stateChanged = $true
                & $result $s 'Applied' $null
            }
        }
        if ($wsState.Count -eq 0) { [void]$state.environments.Remove($ws) }
    }
    if ($stateChanged) {
        $state.schemaVersion = 1
        Write-DGJson -Path (Get-DGClaudeProvisionStatePath) -InputObject $state
    }
    # Verify: every applied setting must now read back as in sync.
    $applied = @($results | Where-Object Result -eq 'Applied')
    if ($applied) {
        $after = @(Get-DGClaudeProvisionPlan -Workspace $Workspace -Config $cfg)
        foreach ($r in $applied) {
            $now2 = $after | Where-Object { $_.Workspace -eq $r.Workspace -and $_.Setting -eq $r.Setting } | Select-Object -First 1
            $ok = if ($r.Action -eq 'Remove') { -not $now2 } else { $now2 -and $now2.Action -eq 'InSync' }
            if (-not $ok) { $r.Result = 'VerifyFailed'; $r.Detail = "after applying: $(if ($now2) { $now2.Action } else { 'absent' })" }
        }
    }
    return $results
}

#endregion

#region Diagnostics

Register-DGProvider -Name 'Claude' -Order 20 -Status {
    $exe = try { Get-DGClaudeExecutable } catch { "NOT FOUND: $($_.Exception.Message)" }
    [ordered]@{
        ClaudeExecutable   = $exe
        ClaudeEnvironments = (Get-DGClaudeEnvironment | ForEach-Object { "$($_.Command)=$($_.ConfigDirectory)" }) -join ', '
        ClaudeLegacyGate   = if ((Get-DGClaudeLegacyGate).Enabled) { 'Enabled' } else { 'Disabled' }
        SessionClaudeConfigDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { '(unset)' }
    }
} -Doctor {
    param([switch]$SkipIdentity)
    $area = 'Claude'
    try { $cfg = Get-DGClaudeConfig; New-DGCheck $area 'Provider configuration' OK "$(@($cfg.environments).Count) environments" }
    catch { New-DGCheck $area 'Provider configuration' FAIL $_.Exception.Message 'Fix config/claude.json and re-run Install.ps1.'; return }
    $exe = $null
    try {
        $exe = Get-DGClaudeExecutable -Config $cfg
        $saved = Get-DGLastExitCode
        $ver = (& $exe --version 2>$null | Select-Object -First 1); Set-DGLastExitCode $saved
        New-DGCheck $area 'Executable' OK "$exe ($ver)"
    }
    catch { New-DGCheck $area 'Executable' FAIL $_.Exception.Message 'Install Claude Code (native installer).' }
    $guarded = @(Get-DGGuardedVariable -Config $cfg)
    if ($guarded) { New-DGCheck $area 'Provider override variables' WARN ($guarded -join ', ') 'Launchers refuse work while these are set; remove them from your environment.' }
    else { New-DGCheck $area 'Provider override variables' OK 'none set' }
    $root = (Get-DGDevice).workspaceRoot
    foreach ($e in Get-DGClaudeEnvironment -Config $cfg) {
        if (Test-DGPathWithin -Path $e.ConfigDirectory -Root $root) {
            New-DGCheck $area "$($e.Command) config location" FAIL "$($e.ConfigDirectory) is inside the workspace root" 'Configuration directories hold credentials; keep them outside workspaces and Git.'
        }
        if (-not (Test-Path -LiteralPath $e.ConfigDirectory -PathType Container)) {
            New-DGCheck $area "$($e.Command) config directory" WARN "Missing: $($e.ConfigDirectory)" 'Re-run Install.ps1, then authenticate.'
            continue
        }
        if ($SkipIdentity -or -not $exe) { New-DGCheck $area "$($e.Command) identity" INFO 'skipped'; continue }
        $r = Test-DGClaudeIdentity -Workspace $e.Workspace -Executable $exe
        $desc = "$($e.ConfigDirectory) | $(Get-DGProp $r.AuthStatus 'orgName') / $(Get-DGProp $r.AuthStatus 'subscriptionType')"
        switch ($r.Status) {
            'Valid' { New-DGCheck $area "$($e.Command) identity" OK $(if ($r.ShareNote) { "$desc | $($r.ShareNote)" } else { $desc }) }
            'NotAuthenticated' { New-DGCheck $area "$($e.Command) identity" WARN 'Not logged in' (Get-DGIdentityRemedy $r $e.Command) }
            'NotEnrolled' { New-DGCheck $area "$($e.Command) identity" WARN "$desc | not enrolled" (Get-DGIdentityRemedy $r $e.Command) }
            default { New-DGCheck $area "$($e.Command) identity" FAIL ($r.Problems -join ' ') (Get-DGIdentityRemedy $r $e.Command) }
        }
    }
    try {
        $plan = @(Get-DGClaudeProvisionPlan -Config $cfg)
        if (-not $plan) { New-DGCheck $area 'Provisioned settings' INFO 'none configured' }
        foreach ($g in $plan | Group-Object Command) {
            $steps = @($g.Group); $check = "$($g.Name) settings"
            $blocked = @($steps | Where-Object Action -eq 'Blocked')
            $conflict = @($steps | Where-Object Action -eq 'Conflict')
            $pending = @($steps | Where-Object Action -in $script:DGChangeActions)
            if ($blocked) { New-DGCheck $area $check WARN $blocked[0].Detail 'Fix the configuration directory or settings.json, then run dg-claude-provision.' }
            elseif ($conflict) { New-DGCheck $area $check WARN "differs from configuration: $(($conflict.Setting) -join ', ')" "Review $($steps[0].SettingsPath); dg-claude-provision -Workspace $($steps[0].Workspace) -Force overwrites (a backup is kept)." }
            elseif ($pending) { New-DGCheck $area $check WARN "pending: $(($pending | ForEach-Object { "$($_.Action.ToLowerInvariant()) $($_.Setting)" }) -join ', ')" 'dg-claude-provision' }
            else { New-DGCheck $area $check OK "in sync: $(($steps.Setting) -join ', ')" }
        }
    }
    catch { New-DGCheck $area 'Provisioned settings' FAIL $_.Exception.Message 'Fix the provision items in config/claude.json and re-run Install.ps1.' }
    $legacy = @(Get-DGClaudeLegacyPath -Config $cfg | Where-Object { Test-Path -LiteralPath $_ })
    $gate = Get-DGClaudeLegacyGate
    if ($legacy) { New-DGCheck $area 'Legacy environment' INFO "Present: $($legacy -join ', '); gate $(if ($gate.Enabled) { 'enabled' } else { 'disabled' })" }
    else { New-DGCheck $area 'Legacy environment' OK "Not present; gate $(if ($gate.Enabled) { 'enabled' } else { 'disabled' })" }
}

#endregion

Set-Alias -Name dg-claude-status -Value Get-DGClaudeEnvironmentStatus
Set-Alias -Name dg-claude-enroll -Value Register-DGClaudeIdentity
Set-Alias -Name dg-claude-provision -Value Invoke-DGClaudeProvision

Export-ModuleMember -Function * -Alias dg-claude-status, dg-claude-enroll, dg-claude-provision
