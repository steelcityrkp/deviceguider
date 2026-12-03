BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking
    Import-DGSource
    $script:HomeOrg = 'aaaaaaaa-0000-0000-0000-000000000001'
}

Describe 'Claude launchers' {
    BeforeEach {
        $script:sb = New-DGTestSandbox
        Initialize-DGClaudeCommands
        Add-TestIdentity -Workspace home -OrgId $HomeOrg
        Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.home -OrgId $HomeOrg
        $script:homePath = Join-Path $sb.WorkspaceRoot 'Home'
        $script:startDir = $PSScriptRoot
        Set-Location $startDir
    }
    AfterEach { Set-Location $PSScriptRoot; Remove-DGTestSandbox $script:sb }

    Context 'argument forwarding' {
        It 'forwards arguments verbatim to the real executable' {
            $argv = @('-p', 'hello world', 'quote"inside', 'tab	char', '--output-format=json', 'ünïcödé ✓', 'trailing\', 'C:\dir with space\', '-c', '--model', 'globex')
            claude-home @argv | Out-Null
            $inv = @(Get-MockInvocation $sb -Work)
            $inv.Count | Should -Be 1
            @($inv[0].args) | Should -Be $argv
        }
        It 'forwards an empty-string argument' {
            claude-home -p '' | Out-Null
            @((Get-MockInvocation $sb -Work)[0].args) | Should -Be @('-p', '')
        }
        It 'forwards literal arguments as typed at the prompt' {
            claude-home -p --verbose 'x y' | Out-Null
            @((Get-MockInvocation $sb -Work)[0].args) | Should -Be @('-p', '--verbose', 'x y')
        }
        It 'forwards a quoted end-of-options marker (PowerShell itself consumes a bare --)' {
            claude-home -p '--' '-starts-with-dash' | Out-Null
            @((Get-MockInvocation $sb -Work)[0].args) | Should -Be @('-p', '--', '-starts-with-dash')
        }
        It 'uses the workspace configuration directory' {
            claude-home -p hi | Out-Null
            (Get-MockInvocation $sb -Work)[0].configDir | Should -Be $sb.ClaudeDirs.home
        }
    }

    Context 'output, exit codes and pipelines' {
        It 'adds nothing to machine-readable stdout' {
            $out = claude-home -p hi --output-format json
            $out | Should -Be 'MOCK-OUTPUT'
        }
        It 'propagates the native exit code' {
            $env:MOCK_CLAUDE_EXIT = '7'
            claude-home -p hi | Out-Null
            $LASTEXITCODE | Should -Be 7
            $env:MOCK_CLAUDE_EXIT = $null
            claude-home -p hi | Out-Null
            $LASTEXITCODE | Should -Be 0
        }
        It 'forwards pipeline input to stdin' {
            'line one', 'line two' | claude-home -p summarize | Out-Null
            $inv = (Get-MockInvocation $sb -Work)[0]
            $inv.stdin | Should -Match 'line one'
            $inv.stdin | Should -Match 'line two'
        }
        It 'can be captured by a caller' {
            $r = claude-home -p hi
            $r | Should -Be 'MOCK-OUTPUT'
        }
    }

    Context 'working directory and environment' {
        It 'preserves the working directory inside the workspace' {
            $sub = New-Item -ItemType Directory (Join-Path $homePath 'project\src') -Force
            Set-Location $sub
            claude-home -p hi | Out-Null
            (Get-MockInvocation $sb -Work)[0].cwd | Should -Be $sub.FullName
            (Get-Location).ProviderPath | Should -Be $sub.FullName
        }
        It 'starts in the workspace root when invoked elsewhere, and restores the location' {
            Set-Location $sb.Root
            claude-home -p hi | Out-Null
            (Get-MockInvocation $sb -Work)[0].cwd | Should -Be $homePath
            (Get-Location).ProviderPath | Should -Be $sb.Root
        }
        It 'does not stay in another workspace' {
            Set-Location (Join-Path $sb.WorkspaceRoot 'Acme')
            claude-home -p hi | Out-Null
            (Get-MockInvocation $sb -Work)[0].cwd | Should -Be $homePath
        }
        It 'does not treat a link into another workspace as inside this one' {
            $link = Join-Path $homePath 'acmelink'
            New-Item -ItemType Junction -Path $link -Target (Join-Path $sb.WorkspaceRoot 'Acme') | Out-Null
            Set-Location $link
            claude-home -p hi | Out-Null
            (Get-MockInvocation $sb -Work)[0].cwd | Should -Be $homePath
        }
        It 'restores a pre-existing CLAUDE_CONFIG_DIR' {
            $env:CLAUDE_CONFIG_DIR = 'C:\somewhere\else'
            claude-home -p hi | Out-Null
            $env:CLAUDE_CONFIG_DIR | Should -Be 'C:\somewhere\else'
            (Get-MockInvocation $sb -Work)[0].configDir | Should -Be $sb.ClaudeDirs.home
        }
        It 'leaves CLAUDE_CONFIG_DIR unset when it was unset' {
            $env:CLAUDE_CONFIG_DIR = $null
            claude-home -p hi | Out-Null
            Test-Path Env:CLAUDE_CONFIG_DIR | Should -BeFalse
        }
        It 'restores state when the launch fails' {
            $env:CLAUDE_CONFIG_DIR = 'keep-me'
            Set-Location $sb.Root
            Remove-Item (Join-Path $sb.ClaudeDirs.home 'mock-auth.json')
            { claude-home -p hi } | Should -Throw
            $env:CLAUDE_CONFIG_DIR | Should -Be 'keep-me'
            (Get-Location).ProviderPath | Should -Be $sb.Root
        }
    }

    Context 'fail-safe behavior' {
        It 'refuses work when not authenticated, without invoking work' {
            Clear-MockIdentity $sb.ClaudeDirs.home
            { claude-home -p hi } | Should -Throw '*NotAuthenticated*auth login*'
            $LASTEXITCODE | Should -Be 1
            @(Get-MockInvocation $sb -Work).Count | Should -Be 0
        }
        It 'refuses work when the identity is not enrolled' {
            { claude-acme -p hi } | Should -Throw '*'
            Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.acme -OrgId 'acme-org' -OrgName 'Acme Corp' -SubscriptionType team
            { claude-acme -p hi } | Should -Throw '*NotEnrolled*dg-claude-enroll acme*'
            @(Get-MockInvocation $sb -Work).Count | Should -Be 0
        }
        It 'refuses work when the identity contract is violated' {
            Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.home -OrgId 'some-other-org'
            { claude-home -p hi } | Should -Throw '*Mismatch*orgId*'
            @(Get-MockInvocation $sb -Work).Count | Should -Be 0
        }
        It 'refuses work when the reported configuration directory differs' {
            Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.home -OrgId $HomeOrg -ReportedConfigDirectory 'C:\elsewhere'
            { claude-home -p hi } | Should -Throw '*configDirectory*'
        }
        It 'refuses when another workspace''s organization is used' {
            Add-TestIdentity -Workspace acme -OrgId $HomeOrg -SubscriptionType team
            Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.acme -OrgId $HomeOrg -OrgName 'Acme Corp' -SubscriptionType team
            { claude-acme -p hi } | Should -Throw "*enrolled for workspace 'home'*"
        }
        It 'keeps authentication commands available when <State>' -TestCases @(
            @{ State = 'unauthenticated'; Setup = { Clear-MockIdentity $sb.ClaudeDirs.home } }
            @{ State = 'mismatched'; Setup = { Set-MockIdentity -ConfigDirectory $sb.ClaudeDirs.home -OrgId 'wrong' } }
        ) {
            param($State, $Setup)
            & $Setup
            claude-home auth login --claudeai | Out-Null
            claude-home auth logout | Out-Null
            claude-home --version | Out-Null
            $inv = @(Get-MockInvocation $sb)
            ($inv | Where-Object { $_.args[0] -eq 'auth' -and $_.args[1] -eq 'login' }).configDir | Should -Be $sb.ClaudeDirs.home
            ($inv | Where-Object { $_.args[0] -eq 'auth' -and $_.args[1] -eq 'logout' }) | Should -Not -BeNullOrEmpty
        }
        It 'refuses work while provider-override variables are set' {
            $env:ANTHROPIC_API_KEY = 'sk-test'
            { claude-home -p hi } | Should -Throw '*ANTHROPIC_API_KEY*'
            claude-home auth status 3>$null | Out-Null   # recovery still allowed, with a warning
            $env:DG_ALLOW_PROVIDER_ENV = '1'
            claude-home -p hi | Out-Null
            @(Get-MockInvocation $sb -Work).Count | Should -Be 1
        }
        It 'refuses --add-dir into another workspace (<Form>)' -TestCases @(
            @{ Form = 'separate'; Argv = { @('--add-dir', (Join-Path $sb.WorkspaceRoot 'Acme\x')) } }
            @{ Form = 'equals'; Argv = { @("--add-dir=$(Join-Path $sb.WorkspaceRoot 'Globex')") } }
            @{ Form = 'parent root'; Argv = { @('--add-dir', $sb.WorkspaceRoot) } }
            @{ Form = 'relative'; Argv = { @('--add-dir', '..\Acme') } }
        ) {
            param($Form, $Argv)
            $a = @(& $Argv)
            { claude-home @a -p hi } | Should -Throw '*includes workspace*'
        }
        It 'allows --add-dir within the workspace and deliberate cross-workspace access' {
            claude-home --add-dir (Join-Path $homePath 'docs') -p hi | Out-Null
            $env:DG_ALLOW_CROSS_WORKSPACE = '1'
            claude-home --add-dir (Join-Path $sb.WorkspaceRoot 'Acme') -p hi | Out-Null
            @(Get-MockInvocation $sb -Work).Count | Should -Be 2
        }
        It 'fails safely when the provider configuration is missing' {
            Remove-Item (Join-Path $sb.ConfigRoot 'claude.json')
            { claude-home -p hi } | Should -Throw '*Claude provider configuration not found*'
        }
        It 'fails safely when the device profile is missing' {
            Remove-Item (Join-Path $sb.DGHome 'device.json')
            { claude-home -p hi } | Should -Throw '*device profile not found*'
            @(Get-MockInvocation $sb).Count | Should -Be 0
        }
        It 'fails when the workspace configuration directory is missing' {
            Remove-Item $sb.ClaudeDirs.home -Recurse
            { claude-home -p hi } | Should -Throw '*does not exist*'
        }
    }
}
