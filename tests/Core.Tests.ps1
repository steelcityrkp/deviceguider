BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking
    Import-DGSource
}

Describe 'Path primitives' {
    It 'expands ~ to the user home' {
        Expand-DGPath '~/.claude-home' | Should -Be (Join-Path $HOME '.claude-home')
        Expand-DGPath '~' | Should -Be ([System.IO.Path]::GetFullPath($HOME).TrimEnd('\'))
    }
    It 'treats containment on segment boundaries, case-insensitively' {
        Test-DGPathWithin 'C:\Repos\Home\x' 'C:\Repos\Home' | Should -BeTrue
        Test-DGPathWithin 'c:\repos\home' 'C:\Repos\Home\' | Should -BeTrue
        Test-DGPathWithin 'C:\Repos\HomeX' 'C:\Repos\Home' | Should -BeFalse
        Test-DGPathWithin 'C:\Repos' 'C:\Repos\Home' | Should -BeFalse
    }
    Context 'links' {
        BeforeAll {
            $script:sb = New-DGTestSandbox
            $script:target = Join-Path $sb.WorkspaceRoot 'Acme'
            New-Item -ItemType Directory (Join-Path $target 'deep') | Out-Null
            $script:link = Join-Path $sb.WorkspaceRoot 'Home\to-acme'
            New-Item -ItemType Junction -Path $link -Target $target | Out-Null
        }
        AfterAll { Remove-DGTestSandbox $script:sb }
        It 'resolves junctions in any path segment' {
            Resolve-DGRealPath (Join-Path $link 'deep') | Should -Be (Join-Path $target 'deep')
        }
        It 'keeps non-existent trailing segments' {
            Resolve-DGRealPath (Join-Path $link 'nope\x') | Should -Be (Join-Path $target 'nope\x')
        }
    }
}

Describe 'JSON and device profile' {
    BeforeEach { $script:sb = New-DGTestSandbox -NoDevice }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'round-trips JSON atomically without BOM' {
        $p = Join-Path $sb.Root 'x\y.json'
        Write-DGJson -Path $p -InputObject @{ a = 1 }
        (Read-DGJson $p).a | Should -Be 1
        [System.IO.File]::ReadAllBytes($p)[0] | Should -Not -Be 0xEF
    }
    It 'fails with an actionable message when the device profile is missing' {
        { Get-DGDevice } | Should -Throw '*Run Install.ps1 -ConfigPath*'
    }
    It 'rejects a relative workspace root' {
        @{ workspaceRoot = 'Repos' } | ConvertTo-Json | Set-Content (Join-Path $sb.DGHome 'device.json')
        { Get-DGDevice } | Should -Throw '*must be absolute*'
    }
    It 'reports invalid JSON clearly' {
        'not json' | Set-Content (Join-Path $sb.DGHome 'device.json')
        { Get-DGDevice } | Should -Throw '*not valid JSON*'
    }
}
