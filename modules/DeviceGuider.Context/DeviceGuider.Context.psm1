#Requires -Version 7.2
<#
    DeviceGuider.Context
    Workspace definitions (config/workspaces/<id>.json: what a workspace needs, by name and id),
    workspace contexts (the environment variables that point each tool at the workspace's own
    login store), workspace-aware shells (ws-<id> / ws-leave) and read-only login probes for
    Azure CLI, Basecamp CLI and GitHub CLI.

    Credentials never pass through DeviceGuider: each tool keeps its own login in its own store.
    DeviceGuider only selects the store (AZURE_CONFIG_DIR, BASECAMP_PROFILE) and reports who is
    signed in where. The Claude provider adds CLAUDE_CONFIG_DIR to the same context.
#>
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Core\DeviceGuider.Core.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Workspaces\DeviceGuider.Workspaces.psm1')

# Every variable a workspace context may set. Entering a context sets or clears all of them, so
# contexts replace each other and never stack. BROWSER (the browser that tools such as Claude Code
# open for sign-ins) is resolved by another module through Register-DGContextVariable.
$script:DGContextVariables = 'DG_WORKSPACE', 'AZURE_CONFIG_DIR', 'BASECAMP_PROFILE', 'BROWSER'
$script:DGContextResolvers = [ordered]@{}
$script:DGAzureDeviceLoginUrl = 'https://microsoft.com/devicelogin'
$script:DGGuidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

#region Workspace definitions

function Get-DGDefinitionProp($Object, [string]$Name) {
    if ($null -ne $Object -and $null -ne $Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return $null
}

# Repository addresses git can clone: https/http, ssh, file, or scp-like user@host:path.
$script:DGRepoUrlPattern = '^((https?|ssh|file)://\S+|[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:\S+)$'

function Get-DGRepositoryFolderName {
    <# The folder git clone would choose: the address's last segment without '.git'. #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Url)
    $leaf = ($Url.TrimEnd('/', '\') -split '[/\\:]')[-1]
    if ($leaf.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) { $leaf = $leaf.Substring(0, $leaf.Length - 4) }
    return $leaf
}

function Test-DGRelativeDefinitionPath([string]$Path, [string]$What) {
    <# A path below a folder: relative, no '..', no characters Windows refuses. Returns it with backslashes. #>
    $p = $Path.Trim() -replace '/', '\'
    if (-not $p -or [System.IO.Path]::IsPathRooted($p) -or $p -match '(^|\\)\.\.?(\\|$)' -or $p.IndexOfAny([System.IO.Path]::GetInvalidPathChars()) -ge 0 -or $p -match '[:*?"<>|]') {
        throw "$What '$Path' must be a relative path inside the folder (no drive, no '..')."
    }
    return $p.TrimEnd('\')
}

function Get-DGWorkspaceDefinition {
    <#
        Loads and validates config/workspaces/<id>.json (optional, one per workspace).
        Returns normalized definitions; sections that are absent are $null.
    #>
    [CmdletBinding()] param([string]$Id)
    $dir = Join-Path (Get-DGConfigRoot) 'workspaces'
    $wsReg = @((Get-DGWorkspaceRegistry).workspaces)
    $wsIds = @($wsReg | ForEach-Object { [string]$_.id })
    $defs = [System.Collections.Generic.List[object]]::new()
    $azureDirs = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $what = "Workspace definition '$($f.Name)'"
        $j = Read-DGJson -Path $f.FullName -Description $what
        if ((Get-DGDefinitionProp $j 'schemaVersion') -ne 1) { throw "${what}: unsupported or missing schemaVersion (expected 1)." }
        $ws = [string](Get-DGDefinitionProp $j 'workspace')
        if ($ws -ne $f.BaseName) { throw "${what}: 'workspace' must be '$($f.BaseName)' (the file name)." }
        if ($ws -notin $wsIds) { throw "${what}: workspace '$ws' is not in workspaces.json." }
        foreach ($p in $j.PSObject.Properties.Name) {
            if ($p -notin 'schemaVersion', 'workspace', 'description', 'claude', 'azure', 'github', 'basecamp', 'browser', 'device', 'repositories', 'files', 'git') { throw "${what}: unknown section '$p'." }
        }
        $claude = $null; $azure = $null; $github = $null; $basecamp = $null; $browser = $null; $device = $null; $repos = @(); $files = @(); $git = $null
        if ($null -ne ($rl = Get-DGDefinitionProp $j 'repositories')) {
            $seen = @{}
            $repos = @(foreach ($r in @($rl | Where-Object { $null -ne $_ })) {
                    foreach ($p in @($r.PSObject.Properties | ForEach-Object { $_.Name })) { if ($p -notin 'url', 'directory', 'description') { throw "${what}: unknown repository setting '$p'." } }
                    $url = [string](Get-DGDefinitionProp $r 'url')
                    if ($url -notmatch $script:DGRepoUrlPattern) { throw "${what}: repository url '$url' must be an https://, ssh://, file:// or user@host:path address." }
                    $rd = [string](Get-DGDefinitionProp $r 'directory')
                    if (-not $rd) { $rd = Get-DGRepositoryFolderName $url }
                    $rd = Test-DGRelativeDefinitionPath $rd "${what}: repository directory"
                    if ($seen.ContainsKey($rd.ToLowerInvariant())) { throw "${what}: repository directory '$rd' is listed twice." }
                    $seen[$rd.ToLowerInvariant()] = $true
                    [pscustomobject]@{ Url = $url; Directory = $rd; Description = [string](Get-DGDefinitionProp $r 'description') }
                })
        }
        if ($null -ne ($fl = Get-DGDefinitionProp $j 'files')) {
            $seen = @{}
            $assets = Join-Path (Get-DGConfigRoot) 'assets'
            $files = @(foreach ($x in @($fl | Where-Object { $null -ne $_ })) {
                    foreach ($p in @($x.PSObject.Properties | ForEach-Object { $_.Name })) { if ($p -notin 'path', 'source', 'description') { throw "${what}: unknown file setting '$p'." } }
                    $fp = Test-DGRelativeDefinitionPath ([string](Get-DGDefinitionProp $x 'path')) "${what}: file path"
                    $fs = Test-DGRelativeDefinitionPath ([string](Get-DGDefinitionProp $x 'source')) "${what}: file source (relative to the configuration's assets folder)"
                    if ($seen.ContainsKey($fp.ToLowerInvariant())) { throw "${what}: file '$fp' is listed twice." }
                    $seen[$fp.ToLowerInvariant()] = $true
                    $inRepo = $repos | Where-Object { $fp.StartsWith("$($_.Directory)\", [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
                    if ($inRepo) { throw "${what}: file '$fp' is inside repository '$($inRepo.Directory)'; files in a repository travel with it (git), not with the configuration." }
                    # A source not in the configuration yet is allowed: dg-ws-files -Capture brings it in.
                    $full = Join-Path $assets $fs
                    [pscustomobject]@{ Path = $fp; Source = $fs; SourcePath = $full; Captured = (Test-Path -LiteralPath $full -PathType Leaf); Description = [string](Get-DGDefinitionProp $x 'description') }
                })
        }
        if ($null -ne ($gt = Get-DGDefinitionProp $j 'git')) {
            foreach ($p in @($gt.PSObject.Properties | ForEach-Object { $_.Name })) { if ($p -notin 'userEmail', 'userName') { throw "${what}: unknown git setting '$p'." } }
            $ge = [string](Get-DGDefinitionProp $gt 'userEmail'); $gn = [string](Get-DGDefinitionProp $gt 'userName')
            if ($ge -notmatch '^[^@\s<>]+@[^@\s<>]+$') { throw "${what}: git.userEmail '$ge' is not an email address." }
            if ($gn -match '[\x00-\x1f<>]') { throw "${what}: git.userName '$gn' is invalid." }
            $git = [pscustomobject]@{ UserEmail = $ge; UserName = $gn }
        }
        if ($null -ne ($dv = Get-DGDefinitionProp $j 'device')) {
            # Items are validated by DeviceGuider.Device (the device manifest), which owns their kinds.
            foreach ($p in @($dv.PSObject.Properties | ForEach-Object { $_.Name })) { if ($p -ne 'items') { throw "${what}: unknown device setting '$p'." } }
            $device = [pscustomobject]@{ Items = @(Get-DGDefinitionProp $dv 'items' | Where-Object { $null -ne $_ }) }
        }
        if ($null -ne ($c = Get-DGDefinitionProp $j 'claude')) {
            $lists = @{}
            foreach ($n in 'connectors', 'plugins', 'skills') {
                $v = @(Get-DGDefinitionProp $c $n | Where-Object { $null -ne $_ })
                foreach ($x in $v) { if ($x -isnot [string] -or [string]::IsNullOrWhiteSpace($x)) { throw "${what}: claude.$n must be a list of names." } }
                $lists[$n] = [string[]]$v
            }
            foreach ($pl in $lists.plugins) { if ($pl -notmatch '^[^@\s]+@[^@\s]+$') { throw "${what}: claude plugin '$pl' must be written as name@marketplace." } }
            $markets = foreach ($m in @(Get-DGDefinitionProp $c 'marketplaces' | Where-Object { $null -ne $_ })) {
                $mn = [string](Get-DGDefinitionProp $m 'name'); $ms = [string](Get-DGDefinitionProp $m 'source')
                if (-not $mn -or -not $ms) { throw "${what}: each claude marketplace needs 'name' and 'source'." }
                [pscustomobject]@{ Name = $mn; Source = $ms }
            }
            $claude = [pscustomobject]@{ Connectors = $lists.connectors; Plugins = $lists.plugins; Skills = $lists.skills; Marketplaces = @($markets) }
        }
        if ($null -ne ($a = Get-DGDefinitionProp $j 'azure')) {
            foreach ($g in 'tenantId', 'subscriptionId') {
                $v = Get-DGDefinitionProp $a $g
                if ($v -and $v -notmatch $script:DGGuidPattern) { throw "${what}: azure.$g '$v' is not a GUID." }
            }
            $raw = Get-DGDefinitionProp $a 'configDirectory'
            $cfgDir = Expand-DGPath $(if ($raw) { $raw } else { "~/.azure-$ws" })
            if (Test-DGSamePath $cfgDir (Expand-DGPath '~/.azure')) { throw "${what}: azure.configDirectory may not be the shared ~/.azure." }
            if ($azureDirs.ContainsKey($cfgDir.ToLowerInvariant())) { throw "${what}: azure.configDirectory '$cfgDir' is also used by '$($azureDirs[$cfgDir.ToLowerInvariant()])'." }
            $azureDirs[$cfgDir.ToLowerInvariant()] = $ws
            $azure = [pscustomobject]@{
                ConfigDirectory = $cfgDir
                TenantId = [string](Get-DGDefinitionProp $a 'tenantId'); TenantName = [string](Get-DGDefinitionProp $a 'tenantName')
                SubscriptionId = [string](Get-DGDefinitionProp $a 'subscriptionId'); SubscriptionName = [string](Get-DGDefinitionProp $a 'subscriptionName')
            }
        }
        if ($null -ne ($g = Get-DGDefinitionProp $j 'github')) {
            $orgs = @(Get-DGDefinitionProp $g 'orgs' | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
            $github = [pscustomobject]@{ Login = [string](Get-DGDefinitionProp $g 'login'); Orgs = [string[]]$orgs }
        }
        if ($null -ne ($b = Get-DGDefinitionProp $j 'basecamp')) {
            $prof = [string](Get-DGDefinitionProp $b 'profile'); if (-not $prof) { $prof = $ws }
            if ($prof -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "${what}: basecamp.profile '$prof' is invalid." }
            $acct = [string](Get-DGDefinitionProp $b 'accountId')
            if ($acct -and $acct -notmatch '^\d+$') { throw "${what}: basecamp.accountId '$acct' must be digits." }
            $basecamp = [pscustomobject]@{ Profile = $prof; AccountId = $acct; AccountName = [string](Get-DGDefinitionProp $b 'accountName') }
        }
        if ($null -ne ($br = Get-DGDefinitionProp $j 'browser')) {
            foreach ($p in @($br.PSObject.Properties | ForEach-Object { $_.Name })) { if ($p -notin 'profileName', 'extensions', 'links') { throw "${what}: unknown browser setting '$p'." } }
            $pn = [string](Get-DGDefinitionProp $br 'profileName')
            if (-not $pn) { $pn = [string]($wsReg | Where-Object { $_.id -eq $ws } | Select-Object -First 1).name }
            if ($pn -match '[\x00-\x1f"<>]' -or $pn.Length -gt 64) { throw "${what}: browser.profileName '$pn' is invalid." }
            $exts = foreach ($x in @(Get-DGDefinitionProp $br 'extensions' | Where-Object { $null -ne $_ })) {
                $xn = [string](Get-DGDefinitionProp $x 'name'); $xi = [string](Get-DGDefinitionProp $x 'id')
                if (-not $xn -or $xi -notmatch '^[a-p]{32}$') { throw "${what}: each browser extension needs a 'name' and a 32-letter 'id' (a-p), as in its store address." }
                [pscustomobject]@{ Name = $xn; Id = $xi }
            }
            $links = foreach ($l in @(Get-DGDefinitionProp $br 'links' | Where-Object { $null -ne $_ })) {
                $ln = [string](Get-DGDefinitionProp $l 'name'); $lu = [string](Get-DGDefinitionProp $l 'url')
                if (-not $ln -or $lu -notmatch '^https?://[^\s"<>]+$') { throw "${what}: each browser link needs a 'name' and an http(s) 'url'." }
                [pscustomobject]@{ Name = $ln; Url = $lu }
            }
            $browser = [pscustomobject]@{ ProfileName = $pn; Extensions = @($exts); Links = @($links) }
        }
        $defs.Add([pscustomobject]@{
                PSTypeName = 'DeviceGuider.WorkspaceDefinition'
                Workspace = $ws; Path = $f.FullName; Description = [string](Get-DGDefinitionProp $j 'description')
                Claude = $claude; Azure = $azure; GitHub = $github; Basecamp = $basecamp; Browser = $browser; Device = $device
                Repositories = $repos; Files = $files; Git = $git
            })
    }
    $profiles = @($defs | Where-Object Basecamp | ForEach-Object { $_.Basecamp.Profile })
    $dup = @($profiles | Group-Object | Where-Object Count -gt 1)
    if ($dup) { throw "Workspace definitions: Basecamp profile '$($dup[0].Name)' is used by more than one workspace." }
    $dup = @($defs | Where-Object Browser | ForEach-Object { $_.Browser.ProfileName.ToLowerInvariant() } | Group-Object | Where-Object Count -gt 1)
    if ($dup) { throw "Workspace definitions: browser profile name '$($dup[0].Name)' is used by more than one workspace." }
    if ($Id) { return ($defs | Where-Object Workspace -eq $Id) }
    return $defs
}

#endregion

#region Workspace contexts

function Get-DGContextVariableName { [CmdletBinding()] param() $script:DGContextVariables }

function Register-DGContextVariable {
    <#
        Lets a provider module supply a context variable's value per workspace. -Resolver receives
        the workspace id and returns the value, or $null to clear the variable. A resolver that fails
        clears its variable: entering a context never fails because of it.
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Resolver)
    if ($Name -notin $script:DGContextVariables) { $script:DGContextVariables = @($script:DGContextVariables) + $Name }
    $script:DGContextResolvers[$Name] = $Resolver
}

function Get-DGWorkspaceContext {
    <#
        The environment for a workspace: every context variable, set for this workspace or $null
        (cleared). Tools without a definition for the workspace fall back to their own default
        store, which should be retired or signed out so that this fails safe.
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Id)
    $null = Get-DGWorkspace -Id $Id
    $d = Get-DGWorkspaceDefinition -Id $Id
    $vars = [ordered]@{}
    foreach ($n in $script:DGContextVariables) { $vars[$n] = $null }
    $vars.DG_WORKSPACE = $Id
    if ($d -and $d.Azure) { $vars.AZURE_CONFIG_DIR = $d.Azure.ConfigDirectory }
    if ($d -and $d.Basecamp) { $vars.BASECAMP_PROFILE = $d.Basecamp.Profile }
    foreach ($n in @($script:DGContextResolvers.Keys)) {
        $v = $null
        try { $v = & $script:DGContextResolvers[$n] $Id } catch { $v = $null }
        $vars[$n] = if ([string]::IsNullOrEmpty([string]$v)) { $null } else { [string]$v }
    }
    return $vars
}

function Enter-DGWorkspace {
    <# ws-<id>: go to the workspace and switch this shell to its logins (replacing any other workspace's). #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Id)
    $vars = Get-DGWorkspaceContext -Id $Id
    Set-DGWorkspaceLocation -Id $Id
    foreach ($k in $vars.Keys) { Set-DGEnvironmentVariable -Name $k -Value $vars[$k] }
}

function Exit-DGWorkspace {
    <# ws-leave: clear the workspace context; tools fall back to their default stores. #>
    [CmdletBinding()] param()
    foreach ($k in $script:DGContextVariables) { Set-DGEnvironmentVariable -Name $k -Value $null }
}

function Initialize-DGContextCommands {
    <# ws-<id> (navigate + switch context), ws-leave, and a prompt prefix showing the active workspace. #>
    [CmdletBinding()] param()
    foreach ($w in @((Get-DGWorkspaceRegistry).workspaces)) {
        Set-Item -Path "function:global:ws-$($w.id)" -Value ([scriptblock]::Create("Enter-DGWorkspace -Id '$($w.id)'"))
    }
    Set-Item -Path 'function:global:ws-leave' -Value { Exit-DGWorkspace }
    if (-not (Get-Variable -Name DGPromptInner -Scope Global -ErrorAction SilentlyContinue)) {
        $current = Get-Item -LiteralPath 'function:prompt' -ErrorAction SilentlyContinue
        $global:DGPromptInner = if ($current) { $current.ScriptBlock } else { { "PS $($executionContext.SessionState.Path.CurrentLocation)$('>' * ($nestedPromptLevel + 1)) " } }
        Set-Item -Path 'function:global:prompt' -Value {
            $inner = (& $global:DGPromptInner) -join ''
            if ($env:DG_WORKSPACE) { "[$env:DG_WORKSPACE] $inner" } else { $inner }
        }
    }
}

#endregion

#region Read-only login probes

function Invoke-DGTool {
    <# Runs a CLI with context variables set; returns Found, ExitCode and Output. Never throws for tool failures. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [string[]]$Arguments = @(), [System.Collections.IDictionary]$Variables = @{})
    $cmd = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { return [pscustomobject]@{ Found = $false; ExitCode = $null; Output = '' } }
    $saved = Get-DGLastExitCode
    try {
        $out = Invoke-DGWithEnvironment -Variables $Variables -ScriptBlock { & $cmd.Source @Arguments 2>$null | Out-String }
        $code = Get-DGLastExitCode
    }
    finally { Set-DGLastExitCode $saved }
    [pscustomobject]@{ Found = $true; ExitCode = $code; Output = [string]$out }
}

function ConvertFrom-DGToolJson([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    try { return ($Text | ConvertFrom-Json -DateKind String) } catch { return $null }
}

function Get-DGAzureAccount {
    <#
        Who the Azure CLI is signed in as in a configuration directory ($null = the shared default
        ~/.azure). A directory that does not exist is reported without running az (az would create it).
    #>
    [CmdletBinding()] param([AllowNull()][string]$ConfigDirectory)
    $dir = if ($ConfigDirectory) { $ConfigDirectory } else { Expand-DGPath '~/.azure' }
    $r = [ordered]@{ ConfigDirectory = $dir; Available = $true; SignedIn = $false; TenantId = ''; TenantName = ''; SubscriptionId = ''; SubscriptionName = ''; Detail = '' }
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { $r.Detail = 'no Azure CLI login here yet'; return [pscustomobject]$r }
    $t = Invoke-DGTool -Name 'az' -Arguments @('account', 'show', '-o', 'json', '--only-show-errors') -Variables @{ AZURE_CONFIG_DIR = $(if ($ConfigDirectory) { $ConfigDirectory } else { $null }) }
    if (-not $t.Found) { $r.Available = $false; $r.Detail = 'Azure CLI (az) is not installed'; return [pscustomobject]$r }
    $j = ConvertFrom-DGToolJson $t.Output
    if ($t.ExitCode -ne 0 -or -not $j) { $r.Detail = 'not signed in'; return [pscustomobject]$r }
    $r.SignedIn = $true
    $r.TenantId = [string]$j.tenantId
    $r.TenantName = [string](Get-DGDefinitionProp $j 'tenantDisplayName')
    $r.SubscriptionId = [string]$j.id
    $r.SubscriptionName = [string]$j.name
    return [pscustomobject]$r
}

function Get-DGAzPowerShellContext {
    <# Counts the Az PowerShell module's saved contexts and their tenants (read-only; no accounts or tokens). #>
    [CmdletBinding()] param()
    $r = [ordered]@{ Contexts = 0; Tenants = 0 }
    $path = Join-Path (Expand-DGPath '~/.azure') 'AzureRmContext.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return [pscustomobject]$r }
    try {
        $j = Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json -DateKind String
        $ctx = @(if ($j -and $null -ne $j.PSObject.Properties['Contexts'] -and $j.Contexts) { $j.Contexts.PSObject.Properties.Value })
        $r.Contexts = $ctx.Count
        $r.Tenants = @($ctx | ForEach-Object { if ($null -ne $_.PSObject.Properties['Tenant'] -and $_.Tenant) { [string]$_.Tenant.Id } } | Where-Object { $_ } | Sort-Object -Unique).Count
    }
    catch { }
    return [pscustomobject]$r
}

function Get-DGBasecampAuth {
    <#
        Basecamp CLI login for a profile ($null = whatever the CLI uses without one: its default
        profile if one is set, else the unnamed login; ResolvedProfile says which). An expired access
        token that the CLI can refresh counts as signed in: it is refreshed on the next use.
    #>
    [CmdletBinding()] param([AllowNull()][string]$ProfileName)
    $r = [ordered]@{ Profile = $ProfileName; ResolvedProfile = ''; Available = $true; SignedIn = $false; AccountId = ''; Detail = '' }
    $t = Invoke-DGTool -Name 'basecamp' -Arguments @('auth', 'status', '--json') -Variables @{ BASECAMP_PROFILE = $(if ($ProfileName) { $ProfileName } else { $null }) }
    if (-not $t.Found) { $r.Available = $false; $r.Detail = 'Basecamp CLI (basecamp) is not installed'; return [pscustomobject]$r }
    $j = ConvertFrom-DGToolJson $t.Output
    if (-not $j) { $r.Detail = "no answer (exit $($t.ExitCode))"; return [pscustomobject]$r }
    if (-not $j.ok) {
        $err = [string](Get-DGDefinitionProp $j 'error')
        $r.Detail = if ($err -match 'profile') { "profile '$ProfileName' is not set up" } else { $err }
        return [pscustomobject]$r
    }
    $d = $j.data
    $expired = [bool](Get-DGDefinitionProp $d 'expired')
    $r.SignedIn = [bool](Get-DGDefinitionProp $d 'authenticated') -and (-not $expired -or [bool](Get-DGDefinitionProp $d 'refreshable'))
    $r.AccountId = [string](Get-DGDefinitionProp $d 'account_id')
    $r.ResolvedProfile = [string](Get-DGDefinitionProp $d 'profile')
    if (-not $r.SignedIn) { $r.Detail = if ($expired) { 'login expired' } else { 'not signed in' } }
    return [pscustomobject]$r
}

function Get-DGGitHubState {
    <# The GitHub CLI login (shared by all workspaces: one account) and its organization memberships. #>
    [CmdletBinding()] param()
    $r = [ordered]@{ Available = $true; SignedIn = $false; Login = ''; Orgs = @{}; Detail = '' }
    $t = Invoke-DGTool -Name 'gh' -Arguments @('auth', 'status', '--active', '--hostname', 'github.com', '--json', 'hosts')
    if (-not $t.Found) { $r.Available = $false; $r.Detail = 'GitHub CLI (gh) is not installed'; return [pscustomobject]$r }
    $j = ConvertFrom-DGToolJson $t.Output
    $hostEntry = if ($j -and $j.hosts -and $null -ne $j.hosts.PSObject.Properties['github.com']) { @($j.hosts.'github.com') | Where-Object { $_.active } | Select-Object -First 1 } else { $null }
    if (-not $hostEntry -or $hostEntry.state -ne 'success') { $r.Detail = 'not signed in to github.com'; return [pscustomobject]$r }
    $r.SignedIn = $true; $r.Login = [string]$hostEntry.login
    $m = Invoke-DGTool -Name 'gh' -Arguments @('api', 'user/memberships/orgs?per_page=100')
    foreach ($o in @(ConvertFrom-DGToolJson $m.Output)) { if ($o -and $o.organization) { $r.Orgs[[string]$o.organization.login] = "$($o.state) $($o.role)" } }
    return [pscustomobject]$r
}

#endregion

#region Context checks

function New-DGContextResult([string]$Workspace, [string]$Service, [string]$State, [string]$Summary, [string]$Detail = '', [string]$Remedy = '') {
    [pscustomobject]@{ PSTypeName = 'DeviceGuider.ContextResult'; Workspace = $Workspace; Service = $Service; State = $State; Summary = $Summary; Detail = $Detail; Remedy = $Remedy }
}

function Test-DGWorkspaceContext {
    <#
        Read-only: compares each workspace definition's Azure, Basecamp and GitHub expectations with
        the logins on this device, plus the shared default logins that a workspace without its own
        would fall back to. States: OK, Missing, Mismatch, Warn, Info.
    #>
    [CmdletBinding()] param([string]$Workspace)
    $defs = @(Get-DGWorkspaceDefinition)
    $gh = $null
    foreach ($w in @(Get-DGWorkspace)) {
        if ($Workspace -and $w.Id -ne $Workspace) { continue }
        $d = $defs | Where-Object Workspace -eq $w.Id
        if (-not $d) { continue }
        if ($d.Azure) {
            $a = Get-DGAzureAccount -ConfigDirectory $d.Azure.ConfigDirectory
            $want = if ($d.Azure.TenantName) { $d.Azure.TenantName } elseif ($d.Azure.TenantId) { $d.Azure.TenantId } else { 'its directory' }
            # The Azure CLI opens its own browser (or the Windows account dialog) and ignores BROWSER, so
            # a workspace with an Edge profile signs in with a device code approved in that profile.
            $login = if ($d.Browser) { "ws-$($w.Id); edge-$($w.Id) $script:DGAzureDeviceLoginUrl; az login$(if ($d.Azure.TenantId) { " --tenant $($d.Azure.TenantId)" }) --use-device-code" }
            else { "ws-$($w.Id); az login$(if ($d.Azure.TenantId) { " --tenant $($d.Azure.TenantId)" })" }
            if (-not $a.Available) { New-DGContextResult $w.Id 'Azure' Warn 'az not installed' $a.Detail 'Install the Azure CLI.' }
            elseif (-not $a.SignedIn) { New-DGContextResult $w.Id 'Azure' Missing 'not signed in' "$($a.Detail) ($($a.ConfigDirectory))" $login }
            elseif ($d.Azure.TenantId -and $a.TenantId -ne $d.Azure.TenantId) { New-DGContextResult $w.Id 'Azure' Mismatch "wrong directory" "signed in to tenant $($a.TenantId), expected $want ($($d.Azure.TenantId))" "ws-$($w.Id); az logout; $login" }
            elseif ($d.Azure.SubscriptionId -and $a.SubscriptionId -ne $d.Azure.SubscriptionId) { New-DGContextResult $w.Id 'Azure' Warn "default: $($a.SubscriptionName)" "default subscription is $($a.SubscriptionName), expected $(if ($d.Azure.SubscriptionName) { $d.Azure.SubscriptionName } else { $d.Azure.SubscriptionId })" "ws-$($w.Id); az account set --subscription $($d.Azure.SubscriptionId)" }
            elseif (-not $d.Azure.TenantId) { New-DGContextResult $w.Id 'Azure' Info "signed in: $(if ($a.TenantName) { $a.TenantName } elseif ($d.Azure.TenantName) { $d.Azure.TenantName } else { $a.TenantId })" "tenant $($a.TenantId) is not recorded in the definition" "Add azure.tenantId to $($d.Path)." }
            else { New-DGContextResult $w.Id 'Azure' OK "$(if ($a.TenantName) { $a.TenantName } else { $want }) / $($a.SubscriptionName)" "tenant $($a.TenantId), $($a.ConfigDirectory)" }
        }
        if ($d.Basecamp) {
            $b = Get-DGBasecampAuth -ProfileName $d.Basecamp.Profile
            $name = if ($d.Basecamp.AccountName) { $d.Basecamp.AccountName } elseif ($d.Basecamp.AccountId) { "account $($d.Basecamp.AccountId)" } else { 'its account' }
            # The Basecamp CLI ignores BROWSER: with an Edge profile, print the link (--device-code) and
            # open it in that profile instead of the default browser.
            $device = if ($d.Browser) { ' --device-code' } else { '' }
            $openHint = if ($d.Browser) { "  # open the printed link with: edge-$($w.Id) '<link>'" } else { '' }
            $create = "basecamp profile create $($d.Basecamp.Profile)$(if ($d.Basecamp.AccountId) { " --account $($d.Basecamp.AccountId)" })$device"
            # The context sets BASECAMP_PROFILE even before the profile exists (otherwise the CLI would fall
            # back to the shared default login), and the CLI refuses to create a profile that it names.
            $createCleared = "Remove-Item Env:BASECAMP_PROFILE -ErrorAction Ignore; $create; ws-$($w.Id)$openHint"
            if (-not $b.Available) { New-DGContextResult $w.Id 'Basecamp' Warn 'basecamp not installed' $b.Detail 'Install the Basecamp CLI.' }
            elseif (-not $b.SignedIn) { New-DGContextResult $w.Id 'Basecamp' Missing $b.Detail "profile '$($d.Basecamp.Profile)' for $name" $(if ($b.Detail -match 'not set up') { $createCleared } else { "basecamp auth login -P $($d.Basecamp.Profile)$device$openHint" }) }
            elseif ($d.Basecamp.AccountId -and $b.AccountId -ne $d.Basecamp.AccountId) { New-DGContextResult $w.Id 'Basecamp' Mismatch 'wrong account' "profile '$($d.Basecamp.Profile)' uses account $($b.AccountId), expected $name ($($d.Basecamp.AccountId))" "basecamp profile delete $($d.Basecamp.Profile); $createCleared" }
            elseif (-not $d.Basecamp.AccountId) { New-DGContextResult $w.Id 'Basecamp' Info "signed in: account $($b.AccountId)" 'account id is not recorded in the definition' "Add basecamp.accountId to $($d.Path)." }
            else { New-DGContextResult $w.Id 'Basecamp' OK "$name" "profile '$($d.Basecamp.Profile)', account $($b.AccountId)" }
        }
        if ($d.GitHub -and @($d.GitHub.Orgs).Count) {
            if (-not $gh) { $gh = Get-DGGitHubState }
            if (-not $gh.Available) { New-DGContextResult $w.Id 'GitHub' Warn 'gh not installed' $gh.Detail 'Install the GitHub CLI.' }
            elseif (-not $gh.SignedIn) { New-DGContextResult $w.Id 'GitHub' Missing 'not signed in' $gh.Detail 'gh auth login' }
            elseif ($d.GitHub.Login -and $gh.Login -ne $d.GitHub.Login) { New-DGContextResult $w.Id 'GitHub' Mismatch "signed in as $($gh.Login)" "expected $($d.GitHub.Login)" 'gh auth switch' }
            else {
                $missing = @($d.GitHub.Orgs | Where-Object { -not $gh.Orgs.ContainsKey($_) -or $gh.Orgs[$_] -notmatch '^active' })
                if ($missing) { New-DGContextResult $w.Id 'GitHub' Missing "not in $($missing -join ', ')" "$($gh.Login) is not an active member of $($missing -join ', ')" 'Accept the organization invitation on github.com.' }
                else { New-DGContextResult $w.Id 'GitHub' OK "$($gh.Login) in $($d.GitHub.Orgs -join ', ')" (($d.GitHub.Orgs | ForEach-Object { "$_ ($($gh.Orgs[$_]))" }) -join ', ') }
            }
        }
    }
    if ($Workspace) { return }
    # Shared default logins: what a shell or tool outside any workspace context would use.
    if (@($defs | Where-Object Azure)) {
        $a = Get-DGAzureAccount -ConfigDirectory $null
        if ($a.SignedIn) { New-DGContextResult '(shared)' 'Azure' Warn "~/.azure: $(if ($a.TenantName) { $a.TenantName } else { $a.TenantId })" 'the shared default Azure CLI login is used by any shell or tool without a workspace context' 'Once every workspace has its own Azure login: ws-leave; az logout (signs out only the shared Azure CLI login; Az PowerShell is unaffected).' }
        else { New-DGContextResult '(shared)' 'Azure' OK 'CLI signed out' $(if (Test-Path -LiteralPath $a.ConfigDirectory) { 'no shared Azure CLI login' } else { 'no shared ~/.azure' }) }
        $ps = Get-DGAzPowerShellContext
        if ($ps.Contexts -gt 0) { New-DGContextResult '(shared)' 'Azure PowerShell' Info "$($ps.Contexts) saved context(s), $($ps.Tenants) tenant(s)" 'the Az PowerShell module (Connect-AzAccount) keeps one login store for all workspaces; it ignores AZURE_CONFIG_DIR' }
    }
    if (@($defs | Where-Object Basecamp)) {
        $b = Get-DGBasecampAuth -ProfileName $null
        $owner = if ($b.ResolvedProfile) { $defs | Where-Object { $_.Basecamp -and $_.Basecamp.Profile -eq $b.ResolvedProfile } | Select-Object -First 1 } else { $null }
        if ($b.SignedIn -and $owner) {
            # The CLI's default profile is a workspace's own: logging out "without a profile" would sign that workspace out.
            New-DGContextResult '(shared)' 'Basecamp' Info "default profile: $($b.ResolvedProfile) ($($owner.Workspace))" "shells and tools without a workspace context use the Basecamp CLI's default profile, which is workspace $($owner.Workspace)'s; do not run basecamp auth logout without a profile (it would sign $($owner.Workspace) out)"
        }
        elseif ($b.SignedIn) {
            $which = if ($b.ResolvedProfile) { "default profile '$($b.ResolvedProfile)'" } else { 'unnamed default login' }
            New-DGContextResult '(shared)' 'Basecamp' Warn "default login: account $($b.AccountId)" "the Basecamp CLI's $which is used by any shell or tool without a workspace context" "Once every workspace has its own profile: ws-leave; basecamp auth logout (signs out the $which)."
        }
        else { New-DGContextResult '(shared)' 'Basecamp' OK 'no default login' $b.Detail }
    }
    if (@($defs | Where-Object { $_.GitHub -and @($_.GitHub.Orgs).Count })) {
        if (-not $gh) { $gh = Get-DGGitHubState }
        if ($gh.SignedIn) { New-DGContextResult '(shared)' 'GitHub' Info "$($gh.Login) (one account)" 'the GitHub CLI login is shared by all workspaces (same account, different organizations)' }
    }
}

#endregion

#region Diagnostics

Register-DGProvider -Name 'Context' -Order 30 -Status {
    [ordered]@{
        WorkspaceDefinitions = (@(Get-DGWorkspaceDefinition | ForEach-Object { $_.Workspace }) -join ', ')
        ActiveContext        = if ($env:DG_WORKSPACE) { $env:DG_WORKSPACE } else { '(none)' }
    }
} -Doctor {
    param([switch]$SkipIdentity)
    $area = 'Context'
    try { $defs = @(Get-DGWorkspaceDefinition); New-DGCheck $area 'Workspace definitions' $(if ($defs) { 'OK' } else { 'INFO' }) $(if ($defs) { ($defs.Workspace -join ', ') } else { 'none (config/workspaces/<id>.json)' }) }
    catch { New-DGCheck $area 'Workspace definitions' FAIL $_.Exception.Message 'Fix config/workspaces/*.json and re-run Install.ps1.'; return }
    $root = $null; try { $root = (Get-DGDevice).workspaceRoot } catch { }
    foreach ($d in $defs | Where-Object Azure) {
        if ($root -and (Test-DGPathWithin -Path $d.Azure.ConfigDirectory -Root $root)) {
            New-DGCheck $area "$($d.Workspace) Azure location" FAIL "$($d.Azure.ConfigDirectory) is inside the workspace root" 'Login stores hold credentials; keep them outside workspaces and Git.'
        }
    }
    if ($SkipIdentity) { if ($defs) { New-DGCheck $area 'Logins' INFO 'skipped' }; return }
    $map = @{ OK = 'OK'; Info = 'INFO'; Warn = 'WARN'; Missing = 'WARN'; Mismatch = 'FAIL' }
    foreach ($r in Test-DGWorkspaceContext) {
        New-DGCheck $area "$($r.Workspace) $($r.Service)" $map[$r.State] "$($r.Summary)$(if ($r.Detail) { " - $($r.Detail)" })" $r.Remedy
    }
}

#endregion

Export-ModuleMember -Function *
