BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking
    Import-DGSource
    $script:Org = @{ home = 'aaaaaaaa-0000-0000-0000-000000000001'; acme = 'bbbbbbbb-0000-0000-0000-000000000002' }
    function Get-Store { Get-Content (Join-Path $env:DG_HOME 'identities\claude.json') -Raw | ConvertFrom-Json }
}

Describe 'Provider configuration validation' {
    BeforeEach { $script:sb = New-DGTestSandbox }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'rejects <Case>' -TestCases @(
        @{ Case = 'shared configuration directories'; Mutate = { param($c) $c.environments[1].configDirectory = $c.environments[0].configDirectory }; Msg = '*shared by more than one*' }
        @{ Case = 'the legacy location'; Mutate = { param($c) $c.environments[0].configDirectory = $c.legacy.paths[0] }; Msg = '*legacy configuration location*' }
        @{ Case = 'unknown workspaces'; Mutate = { param($c) $c.environments[0].workspace = 'zzz' }; Msg = '*unknown workspace*' }
        @{ Case = 'the unqualified claude command'; Mutate = { param($c) $c.environments[0].command = 'claude' }; Msg = "*unqualified 'claude'*" }
    ) {
        param($Case, $Mutate, $Msg)
        $p = Join-Path $sb.ConfigRoot 'claude.json'
        $c = Get-Content $p -Raw | ConvertFrom-Json
        & $Mutate $c
        $c | ConvertTo-Json -Depth 10 | Set-Content $p
        { Get-DGClaudeConfig } | Should -Throw $Msg
    }
}

Describe 'Identity validation' {
    BeforeEach { $script:sb = New-DGTestSandbox }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'is Valid only when authenticated, isolated, matching the portable definition and the enrolled contract' {
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.acme -OrgId $Org.acme -OrgName 'Acme Corp' -SubscriptionType team
        (Test-DGClaudeIdentity -Workspace acme).Status | Should -Be 'NotEnrolled'
        Add-TestIdentity -Workspace acme -OrgId $Org.acme -SubscriptionType team
        (Test-DGClaudeIdentity -Workspace acme).Status | Should -Be 'Valid'
    }
    It 'detects a portable-definition mismatch (e.g. Pro logged into a Team environment)' {
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.acme -OrgId $Org.home -OrgName 'Personal' -SubscriptionType pro
        $r = Test-DGClaudeIdentity -Workspace acme
        $r.Status | Should -Be 'Mismatch'
        $r.Problems -join ' ' | Should -Match 'subscriptionType'
    }
    It 'detects a different email in the same organization' {
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.home -OrgId $Org.home -Email 'someone.else@example.test'
        Add-TestIdentity -Workspace home -OrgId $Org.home
        (Test-DGClaudeIdentity -Workspace home).Problems | Should -Contain 'Login email differs from the enrolled identity.'
    }
    It 'does not invoke Claude (and so cannot create the directory) when the configuration directory is missing' {
        Remove-Item $sb.ClaudeDirs.globex -Recurse
        (Test-DGClaudeIdentity -Workspace globex).Status | Should -Be 'NotAuthenticated'
        Test-Path $sb.ClaudeDirs.globex | Should -BeFalse
        @(Get-MockInvocation $sb).Count | Should -Be 0
    }
    It 'reports unparseable auth output as Error' {
        $r = Test-DGClaudeIdentity -Workspace home -AuthStatus ([pscustomobject]@{ loggedIn = $false; parseError = 'boom' })
        $r.Status | Should -Be 'Error'
    }
}

Describe 'Identity enrollment (dg-claude-enroll)' {
    BeforeEach {
        $script:sb = New-DGTestSandbox
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.home -OrgId $Org.home -OrgName 'Personal' -SubscriptionType pro
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.acme -OrgId $Org.acme -OrgName 'Acme Corp' -SubscriptionType team
    }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'enrolls when the operator-supplied org id matches' {
        (Register-DGClaudeIdentity home -ExpectedOrgId $Org.home 6>$null).Status | Should -Be 'Valid'
        $c = (Get-Store).contracts.home
        $c.orgId | Should -Be $Org.home
        $c.verifiedBy | Should -Be 'expected-org-id'
        $c.PSObject.Properties.Name | Should -Not -Contain 'email'
        $c.emailSha256 | Should -Match '^[0-9a-f]{64}$'
    }
    It 'enrolls with explicit typed confirmation' {
        (Register-DGClaudeIdentity acme -Confirmation acme 6>$null).Status | Should -Be 'Valid'
    }
    It 'refuses a wrong expected org id and records nothing' {
        { Register-DGClaudeIdentity home -ExpectedOrgId $Org.acme 6>$null } | Should -Throw '*does not match*'
        Test-Path (Join-Path $env:DG_HOME 'identities\claude.json') | Should -BeFalse
    }
    It 'refuses a wrong confirmation' {
        { Register-DGClaudeIdentity home -Confirmation yes 6>$null } | Should -Throw '*does not match workspace*'
    }
    It 'refuses to enroll an unauthenticated environment' {
        Clear-MockIdentity $sb.ClaudeDirs.home
        { Register-DGClaudeIdentity home -ExpectedOrgId $Org.home 6>$null } | Should -Throw '*not authenticated*auth login*'
    }
    It 'refuses an organization already enrolled for another workspace' {
        Register-DGClaudeIdentity home -ExpectedOrgId $Org.home 6>$null | Out-Null
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.acme -OrgId $Org.home -OrgName 'Acme Corp' -SubscriptionType team
        { Register-DGClaudeIdentity acme -ExpectedOrgId $Org.home 6>$null } | Should -Throw "*enrolled for workspace 'home'*"
    }
    It 'refuses an identity that violates the portable definition' {
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.acme -OrgId $Org.acme -OrgName 'Acme Corp' -SubscriptionType pro
        { Register-DGClaudeIdentity acme -ExpectedOrgId $Org.acme 6>$null } | Should -Throw '*subscriptionType*'
    }
    It 'requires -Force to replace an existing different contract' {
        Register-DGClaudeIdentity home -ExpectedOrgId $Org.home 6>$null | Out-Null
        $new = 'cccccccc-0000-0000-0000-000000000003'
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.home -OrgId $new -OrgName 'Personal' -SubscriptionType pro
        { Register-DGClaudeIdentity home -ExpectedOrgId $new 6>$null } | Should -Throw '*-Force*'
        (Get-Store).contracts.home.orgId | Should -Be $Org.home
        (Register-DGClaudeIdentity home -ExpectedOrgId $new -Force 6>$null).Status | Should -Be 'Valid'
        (Get-Store).contracts.home.orgId | Should -Be $new
    }
    It 'is idempotent for an already valid identity' {
        Register-DGClaudeIdentity home -ExpectedOrgId $Org.home 6>$null | Out-Null
        (Register-DGClaudeIdentity home -ExpectedOrgId $Org.home 6>$null).Status | Should -Be 'Valid'
    }
}

Describe 'Shared identities (sharesIdentityWith)' {
    BeforeAll {
        function Set-Share {
            <# Edits the sandbox claude.json: environment $From gets sharesIdentityWith $To, then $Extra runs. #>
            param([string]$From, [string]$To, [scriptblock]$Extra)
            $p = Join-Path $sb.ConfigRoot 'claude.json'
            $c = Get-Content $p -Raw | ConvertFrom-Json
            $e = $c.environments | Where-Object workspace -eq $From
            $e | Add-Member -NotePropertyName sharesIdentityWith -NotePropertyValue $To -Force
            if ($Extra) { & $Extra $c }
            $c | ConvertTo-Json -Depth 10 | Set-Content $p
        }
    }
    BeforeEach {
        $script:sb = New-DGTestSandbox
        # globex (team, no orgName expectation) shares acme's identity: same login, own directory.
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.home -OrgId $Org.home -OrgName 'Personal' -SubscriptionType pro
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.acme -OrgId $Org.acme -OrgName 'Acme Corp' -SubscriptionType team
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.globex -OrgId $Org.acme -OrgName 'Acme Corp' -SubscriptionType team
    }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'without a share, the same org in a second environment is a Mismatch' {
        Register-DGClaudeIdentity acme -ExpectedOrgId $Org.acme 6>$null | Out-Null
        { Register-DGClaudeIdentity globex -ExpectedOrgId $Org.acme 6>$null } | Should -Throw "*enrolled for workspace 'acme'*"
        (Test-DGClaudeIdentity -Workspace globex).Status | Should -Be 'Mismatch'
    }
    It 'a valid share enrolls and validates both environments, shown as intended' {
        Set-Share globex acme
        Register-DGClaudeIdentity acme -ExpectedOrgId $Org.acme 6>$null | Out-Null
        $r = Register-DGClaudeIdentity globex -ExpectedOrgId $Org.acme 6>$null
        $r.Status | Should -Be 'Valid'
        $r.SharesIdentityWith | Should -Be 'acme'
        (Get-Store).contracts.globex.orgId | Should -Be $Org.acme
        (Test-DGClaudeIdentity -Workspace acme).Status | Should -Be 'Valid'
        $rows = @(Get-DGClaudeEnvironmentStatus)
        ($rows | Where-Object Workspace -eq 'globex').Identity | Should -Be 'Valid'
        ($rows | Where-Object Workspace -eq 'globex').Detail | Should -Be 'shares identity with acme'
        ($rows | Where-Object Workspace -eq 'acme').Detail | Should -Be 'identity shared with globex'
        # Only the Claude provider's diagnostics: the full doctor would probe other tools.
        $claudeDoctor = (Get-DGProvider | Where-Object Name -eq 'Claude').Doctor
        $checks = @(& $claudeDoctor 6>$null | Where-Object Check -in 'claude-globex identity', 'claude-acme identity')
        $checks.Count | Should -Be 2
        $checks.Status | Should -Not -Contain 'WARN'
        $checks.Status | Should -Not -Contain 'FAIL'
        ($checks | Where-Object Check -eq 'claude-globex identity').Detail | Should -Match 'shares identity with acme'
    }
    It 'a share to the wrong org is a Mismatch and cannot be enrolled' {
        Set-Share globex acme
        Register-DGClaudeIdentity acme -ExpectedOrgId $Org.acme 6>$null | Out-Null
        Register-DGClaudeIdentity home -ExpectedOrgId $Org.home 6>$null | Out-Null
        $other = 'dddddddd-0000-0000-0000-000000000004'
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.globex -OrgId $other -OrgName 'Other' -SubscriptionType team
        { Register-DGClaudeIdentity globex -ExpectedOrgId $other 6>$null } | Should -Throw "*'acme' (whose identity this environment shares) is enrolled with*"
        # The share admits acme's org only: another enrolled workspace's org is still refused.
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.globex -OrgId $Org.home -OrgName 'Personal' -SubscriptionType team
        $r = Test-DGClaudeIdentity -Workspace globex
        $r.Status | Should -Be 'Mismatch'
        $r.Problems -join ' ' | Should -Match "enrolled for workspace 'home'"
        Test-Path (Join-Path $env:DG_HOME 'identities\claude.json') | Should -BeTrue
        (Get-Store).contracts.PSObject.Properties.Name | Should -Not -Contain 'globex'
    }
    It 'a share with a different login email in the same org is a Mismatch' {
        Set-Share globex acme
        Register-DGClaudeIdentity acme -ExpectedOrgId $Org.acme 6>$null | Out-Null
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.globex -OrgId $Org.acme -OrgName 'Acme Corp' -SubscriptionType team -Email 'someone.else@example.test'
        { Register-DGClaudeIdentity globex -ExpectedOrgId $Org.acme 6>$null } | Should -Throw "*differs from the identity enrolled for 'acme'*"
    }
    It 'requires the owner to be enrolled first' {
        Set-Share globex acme
        (Test-DGClaudeIdentity -Workspace globex).Status | Should -Be 'NotEnrolled'
        { Register-DGClaudeIdentity globex -ExpectedOrgId $Org.acme 6>$null } | Should -Throw "*enroll 'acme' first*"
    }
    It 'refuses <Case>' -TestCases @(
        @{ Case = 'an unknown target'; From = 'globex'; To = 'zzz'; Extra = $null; Msg = "*unknown workspace 'zzz'*" }
        @{ Case = 'a share with itself'; From = 'globex'; To = 'globex'; Extra = $null; Msg = '*its own workspace*' }
        @{ Case = 'a chain'; From = 'globex'; To = 'acme'; Extra = { param($c) ($c.environments | Where-Object workspace -eq 'acme') | Add-Member -NotePropertyName sharesIdentityWith -NotePropertyValue 'home' }; Msg = '*a chain*one level deep*' }
        @{ Case = 'a cycle'; From = 'globex'; To = 'acme'; Extra = { param($c) ($c.environments | Where-Object workspace -eq 'acme') | Add-Member -NotePropertyName sharesIdentityWith -NotePropertyValue 'globex' }; Msg = '*a cycle*' }
        @{ Case = 'the shared configuration directory'; From = 'globex'; To = 'acme'; Extra = { param($c) ($c.environments | Where-Object workspace -eq 'globex').configDirectory = ($c.environments | Where-Object workspace -eq 'acme').configDirectory }; Msg = '*shared by more than one environment*own*' }
    ) {
        param($Case, $From, $To, $Extra, $Msg)
        Set-Share $From $To $Extra
        { Get-DGClaudeConfig } | Should -Throw $Msg
    }
}
