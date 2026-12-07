BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking
    Import-DGSource
    $script:AcmeOrg = 'aaaaaaaa-0000-0000-0000-00000000acme'.Replace('acme', '0002')
    $script:HomeOrg = 'aaaaaaaa-0000-0000-0000-000000000001'

    function Set-Definition([string]$Workspace, $Object) {
        $p = Join-Path $sb.ConfigRoot "workspaces\$Workspace.json"
        if ($null -eq $Object) { Remove-Item $p -ErrorAction SilentlyContinue; return }
        $Object | ConvertTo-Json -Depth 10 | Set-Content $p -Encoding utf8
    }
    function Get-AcmeDefinition { Get-Content (Join-Path $sb.ConfigRoot 'workspaces\acme.json') -Raw | ConvertFrom-Json }
    function New-AzureAccount([string]$Tenant = '', [string]$Sub = '', [string]$TenantName = 'T', [switch]$SignedOut) {
        [pscustomobject]@{ ConfigDirectory = 'x'; Available = $true; SignedIn = -not $SignedOut; TenantId = $Tenant; TenantName = $TenantName; SubscriptionId = $Sub; SubscriptionName = 'S'; Detail = $(if ($SignedOut) { 'not signed in' } else { '' }) }
    }
    function New-BasecampAuth([string]$Account = '', [string]$Detail = '', [string]$Resolved = '') {
        [pscustomobject]@{ Profile = 'p'; ResolvedProfile = $Resolved; Available = $true; SignedIn = [bool]$Account; AccountId = $Account; Detail = $Detail }
    }
    function Mock-Probes {
        param($Azure = (New-AzureAccount -SignedOut), $Basecamp = (New-BasecampAuth -Detail "profile 'x' is not set up"), $Shared = (New-AzureAccount -SignedOut), $SharedBasecamp = (New-BasecampAuth -Detail 'not signed in'))
        $script:MockAzure = $Azure; $script:MockBasecamp = $Basecamp; $script:MockSharedAzure = $Shared; $script:MockSharedBasecamp = $SharedBasecamp
        Mock -ModuleName DeviceGuider.Context Get-DGAzureAccount { if ($ConfigDirectory) { $script:MockAzure } else { $script:MockSharedAzure } }
        Mock -ModuleName DeviceGuider.Context Get-DGBasecampAuth { if ($ProfileName) { $script:MockBasecamp } else { $script:MockSharedBasecamp } }
        $script:MockAzPs = [pscustomobject]@{ Contexts = 0; Tenants = 0 }
        Mock -ModuleName DeviceGuider.Context Get-DGAzPowerShellContext { $script:MockAzPs }
        Mock -ModuleName DeviceGuider.Context Get-DGGitHubState { [pscustomobject]@{ Available = $true; SignedIn = $true; Login = 'octo'; Orgs = @{ 'acme-corp' = 'active member' }; Detail = '' } }
    }
}

Describe 'Workspace definitions' {
    BeforeEach { $script:sb = New-DGTestSandbox }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'loads and normalizes the example definitions' {
        $acme = Get-DGWorkspaceDefinition -Id acme
        $acme.Azure.TenantId | Should -Be '00000000-0000-0000-0000-00000000aaaa'
        $acme.Azure.ConfigDirectory | Should -Be (Join-Path $sb.Home '.azure-acme')
        $acme.Basecamp.Profile | Should -Be 'acme'
        $acme.Claude.Plugins | Should -Be @('example-cli@example-tools')
        $acme.Claude.Marketplaces[0].Source | Should -Be 'github:example/claude-plugins'
        (Get-DGWorkspaceDefinition -Id globex).Claude | Should -BeNullOrEmpty
        Get-DGWorkspaceDefinition -Id home | Should -BeNullOrEmpty
    }
    It 'defaults the Basecamp profile to the workspace id and the Azure store to ~/.azure-<id>' {
        Set-Definition home @{ schemaVersion = 1; workspace = 'home'; basecamp = @{ accountName = 'Mine' }; azure = @{} }
        $d = Get-DGWorkspaceDefinition -Id home
        $d.Basecamp.Profile | Should -Be 'home'
        $d.Azure.ConfigDirectory | Should -Be (Expand-DGPath '~/.azure-home')
    }
    It 'rejects <Case>' -ForEach @(
        @{ Case = 'a file name that differs from the workspace'; File = 'home'; Def = @{ schemaVersion = 1; workspace = 'acme' }; Error = "*must be 'home'*" }
        @{ Case = 'an unknown workspace'; File = 'nowhere'; Def = @{ schemaVersion = 1; workspace = 'nowhere' }; Error = '*not in workspaces.json*' }
        @{ Case = 'an unknown section'; File = 'home'; Def = @{ schemaVersion = 1; workspace = 'home'; slack = @{} }; Error = "*unknown section 'slack'*" }
        @{ Case = 'a malformed tenant id'; File = 'home'; Def = @{ schemaVersion = 1; workspace = 'home'; azure = @{ tenantId = 'not-a-guid' } }; Error = '*not a GUID*' }
        @{ Case = 'the shared ~/.azure'; File = 'home'; Def = @{ schemaVersion = 1; workspace = 'home'; azure = @{ configDirectory = '~/.azure' } }; Error = '*shared ~/.azure*' }
        @{ Case = 'a plugin without its marketplace'; File = 'home'; Def = @{ schemaVersion = 1; workspace = 'home'; claude = @{ plugins = @('lonely') } }; Error = '*name@marketplace*' }
        @{ Case = 'a non-numeric Basecamp account'; File = 'home'; Def = @{ schemaVersion = 1; workspace = 'home'; basecamp = @{ accountId = 'abc' } }; Error = '*digits*' }
        @{ Case = 'a Basecamp profile used twice'; File = 'home'; Def = @{ schemaVersion = 1; workspace = 'home'; basecamp = @{ profile = 'acme' } }; Error = '*more than one workspace*' }
        @{ Case = 'a missing schemaVersion'; File = 'home'; Def = @{ workspace = 'home' }; Error = '*schemaVersion*' }
    ) {
        Set-Definition $File $Def
        { Get-DGWorkspaceDefinition } | Should -Throw $Error
    }
}

Describe 'Workspace contexts' {
    BeforeEach {
        $script:sb = New-DGTestSandbox
        Initialize-DGWorkspaceCommands
        Initialize-DGContextCommands
        Initialize-DGClaudeCommands
        Set-Location $PSScriptRoot
    }
    AfterEach {
        Exit-DGWorkspace
        if (Test-Path function:global:claude) { Remove-Item function:global:claude }
        Set-Location $PSScriptRoot
        Remove-DGTestSandbox $script:sb
    }

    It 'sets every context variable for a workspace, clearing what it does not use' {
        $acme = Get-DGWorkspaceContext -Id acme
        $acme.DG_WORKSPACE | Should -Be 'acme'
        $acme.AZURE_CONFIG_DIR | Should -Be (Join-Path $sb.Home '.azure-acme')
        $acme.BASECAMP_PROFILE | Should -Be 'acme'
        $homeCtx = Get-DGWorkspaceContext -Id home
        $homeCtx.DG_WORKSPACE | Should -Be 'home'
        $homeCtx.Contains('AZURE_CONFIG_DIR') | Should -BeTrue
        $homeCtx.AZURE_CONFIG_DIR | Should -BeNullOrEmpty
    }
    It 'ws-<id> switches the shell, replacing the previous workspace, and ws-leave clears it' {
        ws-acme
        (Get-Location).Path | Should -Be (Join-Path $sb.WorkspaceRoot 'Acme')
        $env:DG_WORKSPACE | Should -Be 'acme'
        $env:BASECAMP_PROFILE | Should -Be 'acme'
        ws-home
        $env:DG_WORKSPACE | Should -Be 'home'
        Test-Path Env:AZURE_CONFIG_DIR | Should -BeFalse
        Test-Path Env:BASECAMP_PROFILE | Should -BeFalse
        ws-globex
        ws-leave
        foreach ($n in Get-DGContextVariableName) { Test-Path "Env:$n" | Should -BeFalse }
    }
    It 'shows the active workspace in the prompt' {
        ws-globex
        (prompt) | Should -BeLike '`[globex`] *'
        ws-leave
        (prompt) | Should -Not -BeLike '`[*'
    }
    It 'starts Claude with the whole workspace context and restores the shell afterwards' {
        Add-TestIdentity -Workspace acme -OrgId $AcmeOrg -SubscriptionType team
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.acme -OrgId $AcmeOrg -SubscriptionType team -OrgName 'Acme Corp'
        Add-TestIdentity -Workspace home -OrgId $HomeOrg
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.home -OrgId $HomeOrg
        ws-acme
        claude-home -p hi | Out-Null
        $inv = (Get-MockInvocation $sb -Work)[0]
        $inv.workspace | Should -Be 'home'
        $inv.azureConfigDir | Should -BeNullOrEmpty
        $inv.basecampProfile | Should -BeNullOrEmpty
        $env:DG_WORKSPACE | Should -Be 'acme'
        $env:BASECAMP_PROFILE | Should -Be 'acme'
        Clear-MockLog $sb
        claude-acme -p hi | Out-Null
        $inv = (Get-MockInvocation $sb -Work)[0]
        $inv.workspace | Should -Be 'acme'
        $inv.azureConfigDir | Should -Be (Join-Path $sb.Home '.azure-acme')
        $inv.basecampProfile | Should -Be 'acme'
        $inv.configDir | Should -Be $sb.ClaudeDirs.acme
    }
    It 'sets BROWSER to Edge in the workspace profile once that profile exists, otherwise clears it' {
        # acme has a browser section; its profile folder (DG-acme) does not exist yet.
        (Get-DGWorkspaceContext -Id acme).BROWSER | Should -BeNullOrEmpty
        New-Item -ItemType Directory (Join-Path $sb.EdgeData 'DG-acme') | Out-Null
        $expected = "`"$($sb.Mock)`" --profile-directory=`"DG-acme`""
        (Get-DGWorkspaceContext -Id acme).BROWSER | Should -Be $expected
        (Get-DGWorkspaceContext -Id home).BROWSER | Should -BeNullOrEmpty
        ws-acme
        $env:BROWSER | Should -Be $expected
        ws-home
        Test-Path Env:BROWSER | Should -BeFalse
        ws-acme
        ws-leave
        Test-Path Env:BROWSER | Should -BeFalse
    }
    It 'passes BROWSER to Claude for sign-ins (auth login) and restores the shell afterwards' {
        New-Item -ItemType Directory (Join-Path $sb.EdgeData 'DG-acme') | Out-Null
        $env:BROWSER = 'my-own-browser'
        claude-acme auth login | Out-Null
        $inv = (Get-MockInvocation $sb | Where-Object { $_.args[0] -eq 'auth' -and $_.args[1] -eq 'login' })[0]
        $inv.browser | Should -Be "`"$($sb.Mock)`" --profile-directory=`"DG-acme`""
        $env:BROWSER | Should -Be 'my-own-browser'
    }
    It 'never fails to enter a context because the BROWSER resolver fails' {
        Mock -ModuleName DeviceGuider.Browser Get-DGEdgeWorkspace { throw 'Local State is unreadable' }
        (Get-DGWorkspaceContext -Id acme).BROWSER | Should -BeNullOrEmpty
    }
    It 'makes plain claude mean the active workspace when the legacy gate is on' {
        Add-TestIdentity -Workspace home -OrgId $HomeOrg
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.home -OrgId $HomeOrg
        Set-DGClaudeGateFunction -Enabled $true
        { claude -p hi } | Should -Throw '*gated by DeviceGuider*'
        ws-home
        claude -p hi | Out-Null
        (Get-MockInvocation $sb -Work)[0].configDir | Should -Be $sb.ClaudeDirs.home
    }
}

Describe 'Login checks and dg-map' {
    BeforeEach { $script:sb = New-DGTestSandbox }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'reports missing logins with the commands to fix them' {
        Mock-Probes
        $r = @(Test-DGWorkspaceContext)
        $az = $r | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'Azure' }
        $az.State | Should -Be 'Missing'
        # acme has an Edge profile: device-code logins, approved in that profile (the CLIs ignore BROWSER).
        $az.Remedy | Should -Be 'ws-acme; edge-acme https://microsoft.com/devicelogin; az login --tenant 00000000-0000-0000-0000-00000000aaaa --use-device-code'
        ($r | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'Basecamp' }).Remedy | Should -Be "Remove-Item Env:BASECAMP_PROFILE -ErrorAction Ignore; basecamp profile create acme --account 1000001 --device-code; ws-acme  # open the printed link with: edge-acme '<link>'"
        # globex has no browser section: the plain browser login, unchanged.
        $gx = $r | Where-Object { $_.Workspace -eq 'globex' -and $_.Service -eq 'Azure' }
        if ($gx -and $gx.State -eq 'Missing') { $gx.Remedy | Should -Not -Match 'device-code|edge-' }
        ($r | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'GitHub' }).State | Should -Be 'OK'
        ($r | Where-Object { $_.Workspace -eq 'globex' -and $_.Service -eq 'GitHub' }).State | Should -Be 'Missing'
    }
    It 'reports a login to the wrong directory or account as a mismatch' {
        Mock-Probes -Azure (New-AzureAccount -Tenant '11111111-1111-1111-1111-111111111111') -Basecamp (New-BasecampAuth -Account '999')
        $r = @(Test-DGWorkspaceContext -Workspace acme)
        ($r | Where-Object Service -eq 'Azure').State | Should -Be 'Mismatch'
        ($r | Where-Object Service -eq 'Basecamp').State | Should -Be 'Mismatch'
    }
    It 'accepts matching logins and asks to record ids a definition lacks' {
        Mock-Probes -Azure (New-AzureAccount -Tenant '00000000-0000-0000-0000-00000000aaaa' -Sub '00000000-0000-0000-0000-0000000000a1') -Basecamp (New-BasecampAuth -Account '1000001')
        $r = @(Test-DGWorkspaceContext)
        ($r | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -in 'Azure', 'Basecamp' }).State | Should -Be @('OK', 'OK')
        ($r | Where-Object { $_.Workspace -eq 'globex' -and $_.Service -eq 'Azure' }).State | Should -Be 'Info'
    }
    It 'names the directory from the definition when the Azure CLI does not return its name' {
        Mock-Probes -Azure (New-AzureAccount -Tenant '22222222-2222-2222-2222-222222222222' -TenantName '')
        (Test-DGWorkspaceContext -Workspace globex | Where-Object Service -eq 'Azure').Summary | Should -Be 'signed in: Globex'
    }
    It 'warns about shared default logins that a shell without a workspace would use' {
        Mock-Probes -Shared (New-AzureAccount -Tenant 't') -SharedBasecamp (New-BasecampAuth -Account '42')
        $shared = @(Test-DGWorkspaceContext | Where-Object Workspace -eq '(shared)')
        ($shared | Where-Object Service -eq 'Azure').State | Should -Be 'Warn'
        ($shared | Where-Object Service -eq 'Basecamp').State | Should -Be 'Warn'
        ($shared | Where-Object Service -eq 'Azure').Remedy | Should -BeLike '*az logout*'
        ($shared | Where-Object Service -eq 'Basecamp').Remedy | Should -BeLike '*basecamp auth logout (signs out the unnamed default login)*'
        $shared | Where-Object Service -eq 'Azure PowerShell' | Should -BeNullOrEmpty
    }
    It 'does not suggest a shared Basecamp logout when the default profile is a workspace''s own' {
        Mock-Probes -SharedBasecamp (New-BasecampAuth -Account '42' -Resolved 'acme')
        $bc = Test-DGWorkspaceContext | Where-Object { $_.Workspace -eq '(shared)' -and $_.Service -eq 'Basecamp' }
        $bc.State | Should -Be 'Info'
        $bc.Summary | Should -Be 'default profile: acme (acme)'
        $bc.Detail | Should -BeLike '*do not run basecamp auth logout without a profile*'
        $bc.Remedy | Should -BeNullOrEmpty
    }
    It 'counts an expired Basecamp token as signed in when the CLI can refresh it' -TestCases @(
        @{ Refreshable = $true; SignedIn = $true; Detail = '' }
        @{ Refreshable = $false; SignedIn = $false; Detail = 'login expired' }
    ) {
        param($Refreshable, $SignedIn, $Detail)
        $script:BcJson = @{ ok = $true; data = @{ authenticated = $true; expired = $true; refreshable = $Refreshable; account_id = '1000001'; profile = 'acme' } } | ConvertTo-Json -Compress
        Mock -ModuleName DeviceGuider.Context Invoke-DGTool { [pscustomobject]@{ Found = $true; ExitCode = 0; Output = $script:BcJson } }
        $b = Get-DGBasecampAuth -ProfileName acme
        $b.SignedIn | Should -Be $SignedIn
        $b.Detail | Should -Be $Detail
        $b.ResolvedProfile | Should -Be 'acme'
    }
    It 'shows the shared Az PowerShell store, which no workspace context can separate' {
        Mock-Probes
        $script:MockAzPs = [pscustomobject]@{ Contexts = 9; Tenants = 1 }
        $ps = Test-DGWorkspaceContext | Where-Object { $_.Workspace -eq '(shared)' -and $_.Service -eq 'Azure PowerShell' }
        $ps.State | Should -Be 'Info'
        $ps.Summary | Should -Be '9 saved context(s), 1 tenant(s)'
        (Test-DGWorkspaceContext | Where-Object { $_.Workspace -eq '(shared)' -and $_.Service -eq 'Azure' }).Summary | Should -Be 'CLI signed out'
    }
    It 'maps declared plugins and skills against what is installed' {
        $plugins = Join-Path $sb.ClaudeDirs.acme 'plugins'
        New-Item -ItemType Directory $plugins | Out-Null
        '{"version":2,"plugins":{"example-cli@example-tools":[{"version":"1.0.0"}],"other@x":[{}]}}' | Set-Content (Join-Path $plugins 'installed_plugins.json')
        '{"example-tools":{"source":{"source":"github","repo":"example/claude-plugins"}}}' | Set-Content (Join-Path $plugins 'known_marketplaces.json')
        New-Item -ItemType Directory (Join-Path $sb.ClaudeDirs.home 'skills\notes'), (Join-Path $sb.ClaudeDirs.home 'skills\synced'), (Join-Path $sb.ClaudeDirs.home 'skills\.trash') -Force | Out-Null
        $rows = @(Get-DGWorkspaceMap -SkipIdentity)
        $acmePlugins = $rows | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'Claude plugins' }
        $acmePlugins.State | Should -Be 'Info'
        $acmePlugins.Summary | Should -Be 'not in definition: other@x'
        ($rows | Where-Object { $_.Workspace -eq 'home' -and $_.Service -eq 'Claude skills' }).Summary | Should -Be 'not in definition: notes'
        ($rows | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'Claude connectors' }).State | Should -Be 'Declared'
        ($rows | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'Azure' }).State | Should -Be 'Declared'
        Remove-Item (Join-Path $plugins 'installed_plugins.json')
        ($rows = @(Get-DGWorkspaceMap -SkipIdentity) | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'Claude plugins' }).State | Should -Be 'Missing'
    }
    It 'draws the grid and writes a local HTML page' {
        Mock-Probes
        $out = Show-DGWorkspaceMap -Html 6>&1 | Out-String
        $out | Should -Match 'To do'
        $page = Get-ChildItem (Join-Path $env:DG_HOME 'reports') -Filter 'workspace-map-*.html'
        @($page).Count | Should -Be 1
        $html = Get-Content $page.FullName -Raw
        $html | Should -Match 'Basecamp'
        $html | Should -Match 'basecamp profile create acme'
    }
    It 'adds login checks to dg-doctor unless identity checks are skipped' {
        Mock-Probes
        @(Invoke-DGDoctor -PassThru 6>$null | Where-Object Area -eq 'Context' | Where-Object Check -like 'acme *').Count | Should -BeGreaterThan 0
        @(Invoke-DGDoctor -PassThru -SkipIdentity 6>$null | Where-Object Area -eq 'Context' | Where-Object Check -like 'acme *').Count | Should -Be 0
    }
}
