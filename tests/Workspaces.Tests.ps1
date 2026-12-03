BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking
    Import-DGSource
}

Describe 'Workspace resolution' {
    BeforeEach { $script:sb = New-DGTestSandbox }
    AfterEach { Set-Location $PSScriptRoot; Remove-DGTestSandbox $script:sb }

    It 'resolves the same portable registry against different device roots' -TestCases @(
        @{ Root = 'C:\Source\Repos' }, @{ Root = 'D:\Repos' }, @{ Root = 'E:\' }
    ) {
        param($Root)
        $ws = Get-DGWorkspace -Id acme -WorkspaceRoot $Root
        $ws.Path | Should -Be ([System.IO.Path]::Join($Root, 'Acme'))
        (Get-DGWorkspace -WorkspaceRoot $Root).Id | Should -Be @('home', 'acme', 'globex')
    }
    It 'uses the device profile root by default' {
        (Get-DGWorkspace -Id globex).Path | Should -Be (Join-Path $sb.WorkspaceRoot 'Globex')
    }
    It 'rejects unknown workspaces without falling back' {
        { Get-DGWorkspace -Id nope } | Should -Throw "*Unknown workspace 'nope'*"
    }
    It 'ws-<id> navigates to the workspace' {
        Initialize-DGWorkspaceCommands
        ws-acme
        (Get-Location).ProviderPath | Should -Be (Join-Path $sb.WorkspaceRoot 'Acme')
    }
    It 'ws-<id> fails clearly when the directory is missing' {
        Remove-Item (Join-Path $sb.WorkspaceRoot 'Globex')
        Initialize-DGWorkspaceCommands
        { ws-globex } | Should -Throw '*does not exist*'
    }
    It 'identifies the current workspace through links' {
        $link = Join-Path $sb.WorkspaceRoot 'Home\acmelink'
        New-Item -ItemType Junction -Path $link -Target (Join-Path $sb.WorkspaceRoot 'Acme') | Out-Null
        (Resolve-DGWorkspaceForPath -Path $link).Id | Should -Be 'acme'
        (Resolve-DGWorkspaceForPath -Path (Join-Path $sb.WorkspaceRoot 'Home')).Id | Should -Be 'home'
        Resolve-DGWorkspaceForPath -Path $sb.Root | Should -BeNullOrEmpty
    }
    It 'ws-status reports each workspace' {
        $s = @(Get-DGWorkspaceStatus)
        $s.Count | Should -Be 3
        ($s | Where-Object Id -eq home).Exists | Should -BeTrue
    }
}

Describe 'Workspace registry validation and doctor' {
    BeforeEach { $script:sb = New-DGTestSandbox }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'rejects <Case>' -TestCases @(
        @{ Case = 'duplicate ids'; Mutate = { param($r) $r.workspaces[1].id = 'home' }; Msg = '*duplicate id*' }
        @{ Case = 'path traversal'; Mutate = { param($r) $r.workspaces[0].directory = '..\x' }; Msg = '*single relative directory*' }
        @{ Case = 'absolute dirs'; Mutate = { param($r) $r.workspaces[0].directory = 'C:\x' }; Msg = '*single relative directory*' }
        @{ Case = 'bad type'; Mutate = { param($r) $r.workspaces[0].type = 'team' }; Msg = '*invalid type*' }
    ) {
        param($Case, $Mutate, $Msg)
        $p = Join-Path $sb.ConfigRoot 'workspaces.json'
        $r = Get-Content $p -Raw | ConvertFrom-Json
        & $Mutate $r
        $r | ConvertTo-Json -Depth 5 | Set-Content $p
        { Get-DGWorkspaceRegistry } | Should -Throw $Msg
    }
    It 'ws-doctor passes on a healthy sandbox' {
        $checks = Invoke-DGWorkspaceDoctor -PassThru
        @($checks | Where-Object Status -eq 'FAIL').Count | Should -Be 0
    }
    It 'ws-doctor fails when a workspace physically resolves inside another' {
        $k = Join-Path $sb.WorkspaceRoot 'Acme'
        Remove-Item $k
        New-Item -ItemType Junction -Path $k -Target (Join-Path $sb.WorkspaceRoot 'Home') | Out-Null
        $checks = Invoke-DGWorkspaceDoctor -PassThru
        ($checks | Where-Object { $_.Check -like 'Boundary*' -and $_.Status -eq 'FAIL' }) | Should -Not -BeNullOrEmpty
    }
    It 'ws-doctor flags missing workspace directories' {
        Remove-Item (Join-Path $sb.WorkspaceRoot 'Globex')
        ((Invoke-DGWorkspaceDoctor -PassThru) | Where-Object { $_.Check -like 'globex*' }).Status | Should -Be 'FAIL'
    }
}
