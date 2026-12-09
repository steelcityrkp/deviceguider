#Requires -Version 7.2
<#
    DeviceGuider.Map
    dg-map: one read-only view of every workspace against every service: what the workspace
    definitions want and what this device actually has (Claude login, provisioned settings,
    plugins, skills, connectors, Azure, Basecamp, GitHub), plus the shared default logins.
    Rendered as a terminal grid, or as a local HTML page (never published: it names accounts).
#>
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Core\DeviceGuider.Core.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Workspaces\DeviceGuider.Workspaces.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Context\DeviceGuider.Context.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Claude\DeviceGuider.Claude.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Browser\DeviceGuider.Browser.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Device\DeviceGuider.Device.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Health\DeviceGuider.Health.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Sync\DeviceGuider.Sync.psm1')

$script:DGMapServices = 'Device apps', 'Claude login', 'Claude settings', 'Claude plugins', 'Claude skills', 'Claude connectors', 'Edge profile', 'Edge extensions', 'Azure', 'Azure PowerShell', 'Basecamp', 'GitHub'
$script:DGMapStates = [ordered]@{
    OK       = @{ Symbol = [string][char]0x2714; Color = 'Green'; Html = '#1a7f37' }
    Info     = @{ Symbol = [string][char]0x2022; Color = 'Cyan'; Html = '#0969da' }
    Declared = @{ Symbol = [string][char]0x25CB; Color = 'Gray'; Html = '#6e7781' }
    Warn     = @{ Symbol = [string][char]0x26A0; Color = 'Yellow'; Html = '#9a6700' }
    Missing  = @{ Symbol = [string][char]0x2716; Color = 'Yellow'; Html = '#bc4c00' }
    Mismatch = @{ Symbol = [string][char]0x2716; Color = 'Red'; Html = '#cf222e' }
}

function Read-DGJsonOrNull([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json -DateKind String) } catch { return $null }
}

function Get-DGClaudeInstalledPlugin {
    <# Plugins and marketplaces recorded in a Claude configuration directory (read-only). #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$ConfigDirectory)
    $plugins = @(); $markets = @{}
    $p = Read-DGJsonOrNull (Join-Path $ConfigDirectory 'plugins\installed_plugins.json')
    if ($p -and $null -ne $p.PSObject.Properties['plugins']) { $plugins = @($p.plugins.PSObject.Properties.Name) }
    $m = Read-DGJsonOrNull (Join-Path $ConfigDirectory 'plugins\known_marketplaces.json')
    if ($m) {
        foreach ($e in $m.PSObject.Properties) {
            $src = $e.Value.source
            $markets[$e.Name] = switch ([string]$src.source) {
                'github' { "github:$($src.repo)" }
                'git' { "git:$($src.url)" }
                'directory' { "directory:$($src.path)" }
                default { [string]$src.source }
            }
        }
    }
    [pscustomobject]@{ Plugins = $plugins; Marketplaces = $markets }
}

function Get-DGClaudeConnector {
    <# claude.ai connectors visible to a Claude environment (runs '<exe> mcp list', which checks each one). #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$ConfigDirectory, [Parameter(Mandatory)][string]$Executable)
    $saved = Get-DGLastExitCode
    try { $out = Invoke-DGWithEnvironment -Variables @{ CLAUDE_CONFIG_DIR = $ConfigDirectory } -ScriptBlock { & $Executable mcp list 2>$null | Out-String } }
    finally { Set-DGLastExitCode $saved }
    foreach ($line in ([string]$out -split "`r?`n")) {
        if ($line -match '^claude\.ai (?<name>.+?): .* - (?<status>.+)$') { [pscustomobject]@{ Name = $Matches.name.Trim(); Status = $Matches.status.Trim(); Connected = $Matches.status -match 'Connected' } }
    }
}

function Compare-DGNameSet([string[]]$Wanted, [string[]]$Have) {
    $missing = @($Wanted | Where-Object { $_ -notin $Have })
    $extra = @($Have | Where-Object { $_ -notin $Wanted })
    [pscustomobject]@{ Missing = $missing; Extra = $extra }
}

function Get-DGWorkspaceMap {
    <#
        The rows behind dg-map: Workspace, Service, State (OK, Info, Declared, Warn, Missing,
        Mismatch), Summary, Detail, Remedy. -SkipIdentity skips everything that asks a tool who is
        signed in; -Connectors also asks each Claude environment for its connectors (slower).
    #>
    [CmdletBinding()] param([switch]$SkipIdentity, [switch]$Connectors)
    $row = { param($ws, $svc, $state, $summary, $detail = '', $remedy = '') [pscustomobject]@{ PSTypeName = 'DeviceGuider.ContextResult'; Workspace = $ws; Service = $svc; State = $state; Summary = $summary; Detail = $detail; Remedy = $remedy } }
    $defs = @(Get-DGWorkspaceDefinition)
    $cfg = Get-DGClaudeConfig
    $exe = $null; try { $exe = Get-DGClaudeExecutable -Config $cfg } catch { }
    $plan = @(); try { $plan = @(Get-DGClaudeProvisionPlan -Config $cfg) } catch { }
    foreach ($e in Get-DGClaudeEnvironment -Config $cfg) {
        $ws = $e.Workspace
        $d = $defs | Where-Object Workspace -eq $ws
        $c = if ($d) { $d.Claude } else { $null }
        if (-not (Test-Path -LiteralPath $e.ConfigDirectory -PathType Container)) { & $row $ws 'Claude login' Missing 'no configuration directory' $e.ConfigDirectory 'Run Install.ps1.'; continue }
        # Login
        if ($SkipIdentity -or -not $exe) { & $row $ws 'Claude login' Declared $(if ($e.Subscription) { $e.Subscription } else { 'not checked' }) 'identity not checked' }
        else {
            $r = Test-DGClaudeIdentity -Workspace $ws -Executable $exe
            $who = "$(Get-DGProp $r.AuthStatus 'orgName') / $(Get-DGProp $r.AuthStatus 'subscriptionType')"
            switch ($r.Status) {
                'Valid' { & $row $ws 'Claude login' OK $(if ($r.ShareNote) { "$who, $($r.ShareNote)" } else { $who }) $e.ConfigDirectory }
                'NotAuthenticated' { & $row $ws 'Claude login' Missing 'not signed in' $e.ConfigDirectory (Get-DGIdentityRemedy $r $e.Command) }
                'NotEnrolled' { & $row $ws 'Claude login' Warn "$who (not enrolled)" '' (Get-DGIdentityRemedy $r $e.Command) }
                default { & $row $ws 'Claude login' Mismatch $r.Status ($r.Problems -join ' ') (Get-DGIdentityRemedy $r $e.Command) }
            }
        }
        # Provisioned settings
        $steps = @($plan | Where-Object Workspace -eq $ws)
        if ($steps) {
            $bad = @($steps | Where-Object Action -ne 'InSync')
            if ($bad) { & $row $ws 'Claude settings' Warn "$($bad.Count) not in sync" (($bad | ForEach-Object { "$($_.Setting): $($_.Action)" }) -join ', ') 'dg-claude-provision' }
            else { & $row $ws 'Claude settings' OK ($steps.Setting -join ', ') 'in sync' }
        }
        # Plugins and marketplaces
        $inst = Get-DGClaudeInstalledPlugin -ConfigDirectory $e.ConfigDirectory
        $wantPlugins = if ($c) { @($c.Plugins) } else { @() }
        $wantMarkets = if ($c) { @($c.Marketplaces) } else { @() }
        $cmp = Compare-DGNameSet $wantPlugins $inst.Plugins
        $missingMarkets = @($wantMarkets | Where-Object { -not $inst.Marketplaces.ContainsKey($_.Name) -or $inst.Marketplaces[$_.Name] -ne $_.Source } | ForEach-Object { "$($_.Name) ($($_.Source))" })
        if ($cmp.Missing -or $missingMarkets) {
            & $row $ws 'Claude plugins' Missing "missing: $((@($cmp.Missing) + @($missingMarkets)) -join ', ')" $(if ($cmp.Extra) { "also installed: $($cmp.Extra -join ', ')" }) 'Plugin provisioning is the next DeviceGuider step; until then: claude-<ws> plugin marketplace add / plugin install.'
        }
        elseif ($cmp.Extra) { & $row $ws 'Claude plugins' Info "not in definition: $($cmp.Extra -join ', ')" 'installed but not declared in the workspace definition' }
        elseif ($wantPlugins) { & $row $ws 'Claude plugins' OK ($wantPlugins -join ', ') }
        # Skills (the 'synced' folder is Claude's own copy of account-synced skills; dot-folders such as
        # '.trash', where deleted skills go, are Claude's housekeeping, not skills)
        $haveSkills = @(Get-ChildItem -LiteralPath (Join-Path $e.ConfigDirectory 'skills') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'synced' -and -not $_.Name.StartsWith('.') } | ForEach-Object { $_.Name })
        $wantSkills = if ($c) { @($c.Skills) } else { @() }
        $cmp = Compare-DGNameSet $wantSkills $haveSkills
        if ($cmp.Missing) { & $row $ws 'Claude skills' Missing "missing: $($cmp.Missing -join ', ')" '' 'Skill provisioning is a coming DeviceGuider step.' }
        elseif ($cmp.Extra) { & $row $ws 'Claude skills' Info "not in definition: $($cmp.Extra -join ', ')" }
        elseif ($wantSkills) { & $row $ws 'Claude skills' OK ($wantSkills -join ', ') }
        # Connectors (claude.ai account-level; set up per account in claude.ai, checked here)
        $wantConn = if ($c) { @($c.Connectors) } else { @() }
        if ($Connectors -and $exe) {
            $have = @(Get-DGClaudeConnector -ConfigDirectory $e.ConfigDirectory -Executable $exe)
            $found = foreach ($w in $wantConn) { $have | Where-Object { $_.Name -like "*$w*" -or $w -like "*$($_.Name)*" } | Select-Object -First 1 }
            $missing = @($wantConn | Where-Object { $w = $_; -not ($have | Where-Object { $_.Name -like "*$w*" -or $w -like "*$($_.Name)*" }) })
            $broken = @($found | Where-Object { $_ -and -not $_.Connected })
            if ($missing) { & $row $ws 'Claude connectors' Missing "missing: $($missing -join ', ')" "present: $(if ($have) { ($have.Name -join ', ') } else { 'none' })" 'Add them in claude.ai (Settings > Connectors) while signed in to this account.' }
            elseif ($broken) { & $row $ws 'Claude connectors' Warn "not connected: $($broken.Name -join ', ')" (($broken | ForEach-Object { "$($_.Name): $($_.Status)" }) -join '; ') 'Reconnect them in claude.ai.' }
            elseif ($wantConn) { & $row $ws 'Claude connectors' OK ($wantConn -join ', ') }
            elseif ($have) { & $row $ws 'Claude connectors' Info ($have.Name -join ', ') 'present, none declared' }
        }
        elseif ($wantConn) { & $row $ws 'Claude connectors' Declared "wanted: $($wantConn -join ', ')" 'not checked (dg-map -Connectors)' }
    }
    # Edge profiles: local files only, so checked in every mode.
    Test-DGEdgeWorkspace
    # Repositories, workspace files and commit identity: local checks, so in every mode too.
    try { Test-DGWorkspaceContent } catch { & $row '(device)' 'Workspace content' Warn 'definition error' $_.Exception.Message 'Fix config/workspaces/*.json.' }
    # Device apps ask winget, npm and dotnet: skipped with -SkipIdentity, like the logins.
    # Device health: read from the last dg-health -Record snapshot, so it never scans here.
    try { Test-DGHealthState } catch { & $row '(device)' 'Device health' Warn 'snapshot unreadable' $_.Exception.Message 'dg-health -Record' }
    if (-not $SkipIdentity) { try { Test-DGDeviceState } catch { & $row '(device)' 'Device apps' Warn 'manifest error' $_.Exception.Message 'Fix config/devices.json or the workspace definitions.' } }
    if (-not $SkipIdentity) { Test-DGWorkspaceContext }
    else {
        foreach ($d in $defs) {
            if ($d.Azure) { & $row $d.Workspace 'Azure' Declared $(if ($d.Azure.TenantName) { $d.Azure.TenantName } else { 'own login' }) "login not checked ($($d.Azure.ConfigDirectory))" }
            if ($d.Basecamp) { & $row $d.Workspace 'Basecamp' Declared $(if ($d.Basecamp.AccountName) { $d.Basecamp.AccountName } else { "profile $($d.Basecamp.Profile)" }) 'login not checked' }
            if ($d.GitHub -and @($d.GitHub.Orgs).Count) { & $row $d.Workspace 'GitHub' Declared ($d.GitHub.Orgs -join ', ') 'membership not checked' }
        }
    }
}

function ConvertTo-DGCell([string]$Text, [int]$Width) {
    if ($Text.Length -le $Width) { return $Text.PadRight($Width) }
    return $Text.Substring(0, [Math]::Max(1, $Width - 1)) + [char]0x2026
}

function Export-DGWorkspaceMapHtml {
    [CmdletBinding()] param([Parameter(Mandatory)][object[]]$Rows, [Parameter(Mandatory)][string[]]$Columns, [Parameter(Mandatory)][string]$Path)
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append(@"
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>DeviceGuider workspace map - $(& $enc $env:COMPUTERNAME)</title>
<style>
:root{color-scheme:light dark;--fg:#1f2328;--muted:#656d76;--line:#d0d7de;--bg:#fff;--cell:#f6f8fa}
@media (prefers-color-scheme:dark){:root{--fg:#e6edf3;--muted:#8d96a0;--line:#30363d;--bg:#0d1117;--cell:#161b22}}
body{font:14px/1.45 system-ui,-apple-system,"Segoe UI",sans-serif;color:var(--fg);background:var(--bg);margin:2rem;max-width:1200px}
h1{font-size:1.4rem;margin:0 0 .25rem}p.meta{color:var(--muted);margin:0 0 1.5rem}
table{border-collapse:separate;border-spacing:4px;width:100%}th{text-align:left;font-weight:600;padding:.4rem .5rem;color:var(--muted)}
td{background:var(--cell);border-radius:6px;padding:.45rem .6rem;vertical-align:top}td.svc{background:none;font-weight:600;white-space:nowrap}
td .s{font-weight:600}td .d{display:block;color:var(--muted);font-size:12px;margin-top:2px}td.none{background:none;color:var(--muted)}
.legend span{margin-right:1rem}h2{font-size:1.1rem;margin:2rem 0 .5rem}li{margin:.35rem 0}code{font:12px ui-monospace,Consolas,monospace;background:var(--cell);padding:1px 4px;border-radius:4px}
</style></head><body>
<h1>Workspace map</h1><p class="meta">$(& $enc $env:COMPUTERNAME) &middot; $(Get-Date -Format 'yyyy-MM-dd HH:mm') &middot; DeviceGuider $(& $enc (Get-DGVersion)) &middot; local file, contains account names</p>
<p class="legend">
"@)
    foreach ($k in $script:DGMapStates.Keys) { [void]$sb.Append("<span style=""color:$($script:DGMapStates[$k].Html)"">$($script:DGMapStates[$k].Symbol) $k</span>") }
    [void]$sb.Append('</p><table><tr><th></th>')
    foreach ($col in $Columns) { [void]$sb.Append("<th>$(& $enc $col)</th>") }
    [void]$sb.Append('</tr>')
    foreach ($svc in $script:DGMapServices) {
        if (-not @($Rows | Where-Object Service -eq $svc)) { continue }
        [void]$sb.Append("<tr><td class=""svc"">$(& $enc $svc)</td>")
        foreach ($col in $Columns) {
            $r = $Rows | Where-Object { $_.Service -eq $svc -and $_.Workspace -eq $col } | Select-Object -First 1
            if (-not $r) { [void]$sb.Append('<td class="none">&middot;</td>'); continue }
            $st = $script:DGMapStates[$r.State]
            [void]$sb.Append("<td style=""border-left:4px solid $($st.Html)""><span class=""s"" style=""color:$($st.Html)"">$($st.Symbol)</span> $(& $enc $r.Summary)<span class=""d"">$(& $enc $r.Detail)</span></td>")
        }
        [void]$sb.Append('</tr>')
    }
    [void]$sb.Append('</table>')
    $todo = @($Rows | Where-Object { $_.State -in 'Warn', 'Missing', 'Mismatch' })
    if ($todo) {
        [void]$sb.Append('<h2>To do</h2><ul>')
        foreach ($r in $todo) { [void]$sb.Append("<li><b>$(& $enc $r.Workspace)</b> &middot; $(& $enc $r.Service): $(& $enc $r.Summary)$(if ($r.Remedy) { " &rarr; <code>$(& $enc $r.Remedy)</code>" })</li>") }
        [void]$sb.Append('</ul>')
    }
    [void]$sb.Append('</body></html>')
    New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
    [System.IO.File]::WriteAllText($Path, $sb.ToString(), [System.Text.UTF8Encoding]::new($false))
}

function Show-DGWorkspaceMap {
    <#
        dg-map: grid of services by workspace on this device, then what to do. Read-only.
        -Connectors also checks claude.ai connectors (slower); -SkipIdentity asks no tool who is
        signed in; -Html writes a local HTML page (-Open opens it); -PassThru returns the rows.
    #>
    [CmdletBinding()] param([switch]$SkipIdentity, [switch]$Connectors, [switch]$Html, [switch]$Open, [switch]$PassThru)
    $rows = @(Get-DGWorkspaceMap -SkipIdentity:$SkipIdentity -Connectors:$Connectors)
    if ($PassThru) { return $rows }
    $columns = @(@(Get-DGWorkspace).Id) + @(foreach ($extra in '(device)', '(shared)') { if (@($rows | Where-Object Workspace -eq $extra)) { $extra } })
    $label = 18
    $avail = [Math]::Max(80, $(try { $Host.UI.RawUI.WindowSize.Width } catch { 120 })) - $label - 2
    $w = [Math]::Max(16, [Math]::Min(36, [int][Math]::Floor($avail / $columns.Count) - 1))
    Write-Host ''
    Write-Host ('{0}' -f ''.PadRight($label)) -NoNewline
    foreach ($col in $columns) { Write-Host (' ' + (ConvertTo-DGCell $col $w)) -NoNewline -ForegroundColor White }
    Write-Host ''
    foreach ($svc in $script:DGMapServices) {
        if (-not @($rows | Where-Object Service -eq $svc)) { continue }
        Write-Host (ConvertTo-DGCell $svc $label) -NoNewline -ForegroundColor White
        foreach ($col in $columns) {
            $r = $rows | Where-Object { $_.Service -eq $svc -and $_.Workspace -eq $col } | Select-Object -First 1
            if (-not $r) { Write-Host (' ' + (ConvertTo-DGCell ([string][char]0x00B7) $w)) -NoNewline -ForegroundColor DarkGray; continue }
            $st = $script:DGMapStates[$r.State]
            Write-Host (' ' + (ConvertTo-DGCell "$($st.Symbol) $($r.Summary)" $w)) -NoNewline -ForegroundColor $st.Color
        }
        Write-Host ''
    }
    $todo = @($rows | Where-Object { $_.State -in 'Warn', 'Missing', 'Mismatch' })
    if ($todo) {
        Write-Host ''
        Write-Host 'To do' -ForegroundColor White
        foreach ($r in $todo) {
            Write-Host ("  [{0}] {1}: {2}" -f $r.Workspace, $r.Service, $r.Summary) -ForegroundColor $script:DGMapStates[$r.State].Color
            if ($r.Detail) { Write-Host "      $($r.Detail)" -ForegroundColor Gray }
            if ($r.Remedy) { Write-Host "      -> $($r.Remedy)" -ForegroundColor DarkYellow }
        }
    }
    if ($Html) {
        $path = Join-Path (Join-Path (Get-DGInstallRoot) 'reports') "workspace-map-$(Get-Date -Format 'yyyyMMdd-HHmmss').html"
        Export-DGWorkspaceMapHtml -Rows $rows -Columns $columns -Path $path
        Write-Host ''
        Write-Host "HTML: $path" -ForegroundColor Cyan
        if ($Open) { Invoke-Item -LiteralPath $path }
    }
    Write-Host ''
}

Set-Alias -Name dg-map -Value Show-DGWorkspaceMap

Export-ModuleMember -Function * -Alias dg-map
