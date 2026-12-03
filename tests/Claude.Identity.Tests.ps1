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
