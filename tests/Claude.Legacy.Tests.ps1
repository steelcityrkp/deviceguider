BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking
    Import-DGSource
    $script:Retire = Join-Path (Get-RepoRoot) 'operations\claude\RetireLegacy.ps1'

    function New-LegacyState($sb) {
        $dir = $sb.LegacyPaths[0]
        New-Item -ItemType Directory (Join-Path $dir 'projects\p1') -Force | Out-Null
        Set-Content (Join-Path $dir '.credentials.json') '{"secret":"x"}'
        Set-Content (Join-Path $dir 'settings.json') '{"theme":"dark"}'
        Set-Content (Join-Path $dir 'projects\p1\s.jsonl') 'session'
        Set-Content $sb.LegacyPaths[1] '{"legacy":true}'
        Set-Content $sb.LegacyPaths[2] '{"backup":true}'
    }
    function Get-Snapshot($sb) {
        Get-DGFileHashMap -Paths $sb.LegacyPaths | ConvertTo-Json -Compress
    }
}

Describe 'Legacy retirement' {
    BeforeEach {
        $script:sb = New-DGTestSandbox
        New-LegacyState $sb
        Mock -ModuleName DeviceGuider.Claude Get-DGClaudeProcess { }
        if (Test-Path function:global:claude) { Remove-Item function:global:claude }
    }
    AfterEach {
        if (Test-Path function:global:claude) { Remove-Item function:global:claude }
        Remove-DGTestSandbox $script:sb
    }

    It 'audit is read-only' {
        $before = Get-Snapshot $sb
        $a = & $Retire -Action Audit 6>$null
        @($a.Paths | Where-Object Exists).Count | Should -Be 3
        $a.Gate.Enabled | Should -BeFalse
        Get-Snapshot $sb | Should -Be $before
    }
    It 'archive copies (never moves) and verifies' {
        $before = Get-Snapshot $sb
        $r = & $Retire -Action Archive
        $r.Status | Should -Be 'verified'
        $r.Files | Should -Be 5
        Get-Snapshot $sb | Should -Be $before
        (Test-DGClaudeLegacyArchive -Path $r.Path).Valid | Should -BeTrue
        (Get-Content (Join-Path $r.Path 'manifest.json') -Raw) | Should -Match 'sensitivity'
    }
    It 'archive verification detects tampering' {
        $r = New-DGClaudeLegacyArchive
        Set-Content (Join-Path $r.Path 'payload\.claude\settings.json') 'tampered'
        (Test-DGClaudeLegacyArchive -Path $r.Path).Valid | Should -BeFalse
    }
    It 'gate blocks unqualified claude but not the launchers; ungate reverses it' {
        Add-TestIdentity -Workspace home -OrgId 'org-home'
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.home -OrgId 'org-home'
        Initialize-DGClaudeCommands
        & $Retire -Action Gate 6>$null | Out-Null
        (Get-DGClaudeLegacyGate).Enabled | Should -BeTrue
        { claude -p hi } | Should -Throw '*gated by DeviceGuider*'
        $LASTEXITCODE | Should -Be 1
        claude-home -p hi | Should -Be 'MOCK-OUTPUT'
        @(Get-MockInvocation $sb -Work).Count | Should -Be 1

        $env:DG_ALLOW_UNQUALIFIED_CLAUDE = '1'
        claude -p bypass | Should -Be 'MOCK-OUTPUT'
        $env:DG_ALLOW_UNQUALIFIED_CLAUDE = $null

        # Gate persists into new sessions via Initialize-DGClaudeCommands.
        Remove-Item function:global:claude
        Initialize-DGClaudeCommands
        Test-Path function:global:claude | Should -BeTrue

        & $Retire -Action Ungate 6>$null | Out-Null
        Test-Path function:global:claude | Should -BeFalse
        (Get-DGClaudeLegacyGate).Enabled | Should -BeFalse
    }

    Context 'purge' {
        It 'refuses without the gate' {
            $r = New-DGClaudeLegacyArchive
            { Remove-DGClaudeLegacyState -Archive $r.Path -Confirmation PURGE -Confirm:$false } | Should -Throw '*Enable the legacy gate*'
            Test-Path $sb.LegacyPaths[0] | Should -BeTrue
        }
        It 'refuses when legacy state changed after archiving' {
            $r = New-DGClaudeLegacyArchive; Enable-DGClaudeLegacyGate | Out-Null
            Set-Content (Join-Path $sb.LegacyPaths[0] 'projects\p1\new.jsonl') 'newer session'
            { Remove-DGClaudeLegacyState -Archive $r.Path -Confirmation PURGE -Confirm:$false } | Should -Throw '*changed after the archive*'
            Test-Path $sb.LegacyPaths[0] | Should -BeTrue
        }
        It 'refuses while Claude processes are running' {
            Mock -ModuleName DeviceGuider.Claude Get-DGClaudeProcess { [pscustomobject]@{ ProcessId = 4242 } }
            $r = New-DGClaudeLegacyArchive; Enable-DGClaudeLegacyGate | Out-Null
            { Remove-DGClaudeLegacyState -Archive $r.Path -Confirmation PURGE -Confirm:$false } | Should -Throw '*4242*'
            Test-Path $sb.LegacyPaths[0] | Should -BeTrue
        }
        It 'refuses without the exact confirmation' {
            $r = New-DGClaudeLegacyArchive; Enable-DGClaudeLegacyGate | Out-Null
            { Remove-DGClaudeLegacyState -Archive $r.Path -Confirmation purge -Confirm:$false } | Should -Throw '*cancelled*'
            Test-Path $sb.LegacyPaths[1] | Should -BeTrue
        }
        It 'refuses an invalid archive' {
            $r = New-DGClaudeLegacyArchive; Enable-DGClaudeLegacyGate | Out-Null
            Remove-Item (Join-Path $r.Path 'payload\.claude.json')
            { Remove-DGClaudeLegacyState -Archive $r.Path -Confirmation PURGE -Confirm:$false } | Should -Throw '*not valid*'
        }
        It 'honors -WhatIf' {
            $r = New-DGClaudeLegacyArchive; Enable-DGClaudeLegacyGate | Out-Null
            Remove-DGClaudeLegacyState -Archive $r.Path -Confirmation PURGE -WhatIf | Out-Null
            Test-Path $sb.LegacyPaths[0] | Should -BeTrue
        }
        It 'purges when every precondition holds, and restore reverses it exactly' {
            $before = Get-Snapshot $sb
            $r = & $Retire -Action Archive
            & $Retire -Action Gate 6>$null | Out-Null
            & $Retire -Action Purge -Archive $r.Path -Confirmation PURGE | Out-Null
            foreach ($p in $sb.LegacyPaths) { Test-Path $p | Should -BeFalse }
            (Get-Content (Join-Path $r.Path 'manifest.json') -Raw | ConvertFrom-Json).purgedAt | Should -Not -BeNullOrEmpty

            & $Retire -Action Restore -Archive $r.Path | Out-Null
            Get-Snapshot $sb | Should -Be $before
            { & $Retire -Action Restore -Archive $r.Path } | Should -Throw '*Refusing to overwrite*'
        }
    }
}
