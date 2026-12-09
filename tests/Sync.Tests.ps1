BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking
    Import-DGSource

    function Invoke-TestGit { param([Parameter(ValueFromRemainingArguments)][string[]]$GitArgs) $null = & git @GitArgs 2>&1; if ($LASTEXITCODE) { throw "git $GitArgs failed" } }

    function New-TestRemote {
        <# A bare repository in the sandbox with one commit on main; returns its file:// address and a seed checkout. #>
        param([Parameter(Mandatory)]$Sandbox, [Parameter(Mandatory)][string]$Name, [hashtable]$Files = @{ 'README.md' = 'hello' })
        $bare = Join-Path $Sandbox.Root "remotes\$Name.git"
        $seed = Join-Path $Sandbox.Root "seeds\$Name"
        Invoke-TestGit init --quiet --bare $bare
        Invoke-TestGit clone --quiet $bare $seed
        foreach ($k in $Files.Keys) { $p = Join-Path $seed $k; New-Item -ItemType Directory -Path (Split-Path $p) -Force | Out-Null; Set-Content -LiteralPath $p -Value $Files[$k] }
        Invoke-TestGit -C $seed add -A
        Invoke-TestGit -C $seed -c user.email=seed@example.test commit --quiet -m init
        Invoke-TestGit -C $seed push --quiet origin HEAD:main
        [pscustomobject]@{ Url = 'file:///' + ($bare -replace '\\', '/'); Bare = $bare; Seed = $seed }
    }

    function Push-TestCommit {
        param([Parameter(Mandatory)]$Remote, [string]$File = 'change.txt')
        Add-Content -LiteralPath (Join-Path $Remote.Seed $File) -Value ([guid]::NewGuid())
        Invoke-TestGit -C $Remote.Seed add -A
        Invoke-TestGit -C $Remote.Seed -c user.email=seed@example.test commit --quiet -m change
        Invoke-TestGit -C $Remote.Seed push --quiet origin HEAD:main
    }

    function Set-TestDefinition {
        <# Edits the sandbox's installed acme.json. #>
        param([Parameter(Mandatory)][scriptblock]$Change, [string]$Workspace = 'acme')
        $p = Join-Path $env:DG_CONFIG_ROOT "workspaces\$Workspace.json"
        $d = Get-Content $p -Raw | ConvertFrom-Json
        & $Change $d
        $d | ConvertTo-Json -Depth 10 | Set-Content $p -Encoding utf8
    }

    function Set-TestRepositories {
        param([object[]]$Repositories)
        Set-TestDefinition { param($d) $d | Add-Member -NotePropertyName repositories -NotePropertyValue @($Repositories) -Force }
    }

    function Set-TestDevice([hashtable]$Values) {
        $p = Join-Path $env:DG_HOME 'device.json'
        $d = Get-Content $p -Raw | ConvertFrom-Json
        foreach ($k in $Values.Keys) { $d | Add-Member -NotePropertyName $k -NotePropertyValue $Values[$k] -Force }
        $d | ConvertTo-Json -Depth 5 | Set-Content $p -Encoding utf8
    }

    function New-TestSourceConfig {
        <# A configuration checkout (device.json configPath) that starts as a copy of the installed one. #>
        param([Parameter(Mandatory)]$Sandbox)
        $src = Join-Path $Sandbox.Root 'source-config'
        Copy-Item -LiteralPath $env:DG_CONFIG_ROOT -Destination $src -Recurse
        Set-TestDevice @{ configPath = $src }
        return $src
    }

    function Install-TestSourceConfig([string]$Source) {
        <# What Install.ps1 does for this purpose: the configuration checkout becomes the installed copy. #>
        Copy-Item -Path (Join-Path $Source '*') -Destination $env:DG_CONFIG_ROOT -Recurse -Force
    }
}

Describe 'Workspace definitions: repositories and files' {
    BeforeEach { $script:sb = New-DGTestSandbox }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'reads the example: folder names from the address, or as given' {
        $d = Get-DGWorkspaceDefinition -Id acme
        $d.Repositories.Directory | Should -Be @('acme-app', 'ops\infrastructure')
        $d.Files[0].Path | Should -Be 'CLAUDE.md'
        $d.Files[0].SourcePath | Should -Be (Join-Path $env:DG_CONFIG_ROOT 'assets\workspaces\acme\CLAUDE.md')
        (Get-DGWorkspaceDefinition -Id globex).Repositories | Should -BeNullOrEmpty
    }
    It 'refuses <Case>' -TestCases @(
        @{ Case = 'a folder outside the workspace'; Repos = @(@{ url = 'https://example.test/a.git'; directory = '..\a' }); Files = $null; Message = "*no drive, no '..'*" }
        @{ Case = 'an absolute folder'; Repos = @(@{ url = 'https://example.test/a.git'; directory = 'C:\a' }); Files = $null; Message = "*no drive, no '..'*" }
        @{ Case = 'an address git cannot clone'; Repos = @(@{ url = 'not a url' }); Files = $null; Message = '*must be an https://*' }
        @{ Case = 'the same folder twice'; Repos = @(@{ url = 'https://example.test/a.git' }, @{ url = 'https://other.test/a' }); Files = $null; Message = '*listed twice*' }
        @{ Case = 'an unknown setting'; Repos = @(@{ url = 'https://example.test/a.git'; branch = 'main' }); Files = $null; Message = "*unknown repository setting 'branch'*" }
        @{ Case = 'a file inside a repository'; Repos = @(@{ url = 'https://example.test/a.git' }); Files = @(@{ path = 'a/CLAUDE.md'; source = 'workspaces/acme/CLAUDE.md' }); Message = '*inside repository*' }
        @{ Case = 'a source outside the assets'; Repos = @(); Files = @(@{ path = 'CLAUDE.md'; source = '../claude.json' }); Message = "*no drive, no '..'*" }
        @{ Case = 'a git email that is not one'; Repos = @(); Files = $null; Git = @{ userEmail = 'nobody' }; Message = '*not an email address*' }
        @{ Case = 'an unknown git setting'; Repos = @(); Files = $null; Git = @{ userEmail = 'a@b.example'; signingKey = 'x' }; Message = "*unknown git setting 'signingKey'*" }
    ) {
        param($Repos, $Files, $Git, $Message)
        Set-TestDefinition { param($d) $d.repositories = @($Repos); if ($null -ne $Files) { $d.files = @($Files) }; if ($Git) { $d | Add-Member -NotePropertyName git -NotePropertyValue $Git -Force } }
        { Get-DGWorkspaceDefinition } | Should -Throw $Message
    }
    It 'treats https, ssh and scp-like addresses of one repository as the same' {
        $k = ConvertTo-DGRepositoryKey 'https://github.com/Acme-Corp/App.git'
        ConvertTo-DGRepositoryKey 'git@github.com:acme-corp/app.git' | Should -Be $k
        ConvertTo-DGRepositoryKey 'ssh://git@github.com/acme-corp/app' | Should -Be $k
        ConvertTo-DGRepositoryKey 'https://someone@github.com/acme-corp/app/' | Should -Be $k
        ConvertTo-DGRepositoryKey 'https://github.com/acme-corp/other' | Should -Not -Be $k
    }
}

Describe 'dg-ws-repos' {
    BeforeEach {
        $script:sb = New-DGTestSandbox
        $script:app = New-TestRemote $sb 'app'
        $script:lib = New-TestRemote $sb 'lib'
        Set-TestRepositories @(@{ url = $app.Url }, @{ url = $lib.Url; directory = 'deps/lib' })
        $script:acme = Join-Path $sb.WorkspaceRoot 'Acme'
    }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'clones what is missing, verifies it, and changes nothing the second time' {
        $r = @(Invoke-DGWorkspaceRepository 6>$null)
        $r.Result | Should -Be @('Cloned', 'Cloned')
        Test-Path (Join-Path $acme 'app\README.md') | Should -BeTrue
        Test-Path (Join-Path $acme 'deps\lib\README.md') | Should -BeTrue
        @(Invoke-DGWorkspaceRepository 6>$null).Result | Should -Be @('OK', 'OK')
    }
    It '-WhatIf clones nothing' {
        @(Invoke-DGWorkspaceRepository -WhatIf 6>$null).Result | Should -Be @('WhatIf', 'WhatIf')
        Test-Path (Join-Path $acme 'app') | Should -BeFalse
    }
    It 'clones into an empty folder' {
        New-Item -ItemType Directory (Join-Path $acme 'app') | Out-Null
        (Get-DGRepositoryPlan -Workspace acme | Select-Object -First 1).Action | Should -Be 'Clone'
        (@(Invoke-DGWorkspaceRepository acme 6>$null)[0]).Result | Should -Be 'Cloned'
    }
    It 'leaves a folder with other content alone' {
        New-Item -ItemType Directory (Join-Path $acme 'app') | Out-Null
        Set-Content (Join-Path $acme 'app\notes.txt') 'mine'
        $r = @(Invoke-DGWorkspaceRepository 6>$null)[0]
        $r.Action | Should -Be 'NotRepository'; $r.Result | Should -Be 'Skipped'
        @(Get-ChildItem (Join-Path $acme 'app')).Name | Should -Be 'notes.txt'
    }
    It 'reports a checkout of another repository and leaves it alone' {
        Invoke-TestGit clone --quiet $lib.Url (Join-Path $acme 'app')
        $r = @(Invoke-DGWorkspaceRepository 6>$null)[0]
        $r.Action | Should -Be 'OtherRemote'; $r.Detail | Should -Match 'lib'
        $row = Test-DGWorkspaceContent | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'Repositories' }
        $row.State | Should -Be 'Warn'
    }
    It '-Pull fast-forwards clean checkouts and leaves ones with local changes alone' {
        $null = Invoke-DGWorkspaceRepository 6>$null
        Push-TestCommit $app; Push-TestCommit $lib
        Set-Content (Join-Path $acme 'deps\lib\README.md') 'local edit'
        $r = @(Invoke-DGWorkspaceRepository -Pull 6>$null)
        ($r | Where-Object Item -eq 'app').Result | Should -Be 'Updated'
        ($r | Where-Object Item -eq 'deps\lib').Result | Should -Be 'Skipped'
        Test-Path (Join-Path $acme 'app\change.txt') | Should -BeTrue
        Test-Path (Join-Path $acme 'deps\lib\change.txt') | Should -BeFalse
        (@(Invoke-DGWorkspaceRepository acme -Pull 6>$null) | Where-Object Item -eq 'app').Result | Should -Be 'UpToDate'
    }
    It '-Discover writes a repositories section from the checkouts there' {
        $null = Invoke-DGWorkspaceRepository 6>$null
        $text = Invoke-DGWorkspaceRepository acme -Discover
        $text | Should -BeLike '"repositories": *'
        $list = ('{' + $text + '}' | ConvertFrom-Json).repositories
        $list.url | Should -Be @($app.Url, $lib.Url)
        $list[0].PSObject.Properties['directory'] | Should -BeNullOrEmpty
        $list[1].directory | Should -Be 'deps/lib'
    }
    It 'dg-map and dg-doctor show missing repositories with the command that clones them' {
        $row = Get-DGWorkspaceMap -SkipIdentity | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'Repositories' }
        $row.State | Should -Be 'Missing'; $row.Remedy | Should -Be 'dg-ws-repos acme'
        $null = Invoke-DGWorkspaceRepository 6>$null
        (Invoke-DGDoctor -PassThru -SkipIdentity 6>$null | Where-Object Check -eq 'acme repositories').Status | Should -Be 'OK'
    }
}

Describe 'dg-ws-files' {
    BeforeEach {
        $script:sb = New-DGTestSandbox
        $script:live = Join-Path $sb.WorkspaceRoot 'Acme\CLAUDE.md'
        $script:installed = Join-Path $env:DG_CONFIG_ROOT 'assets\workspaces\acme\CLAUDE.md'
        $script:src = New-TestSourceConfig $sb
        $script:srcFile = Join-Path $src 'assets\workspaces\acme\CLAUDE.md'
        Set-TestRepositories @()
    }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'creates a missing file, then reports it in step' {
        (Get-DGWorkspaceFilePlan -Workspace acme).Action | Should -Be 'Create'
        (Invoke-DGWorkspaceFile 6>$null).Result | Should -Be 'Applied'
        Get-Content $live -Raw | Should -Be (Get-Content $installed -Raw)
        (Get-DGWorkspaceFilePlan -Workspace acme).Action | Should -Be 'InSync'
        (Invoke-DGDoctor -PassThru -SkipIdentity 6>$null | Where-Object Check -eq 'acme workspace files').Status | Should -Be 'OK'
    }
    It '-WhatIf writes nothing' {
        (Invoke-DGWorkspaceFile -WhatIf 6>$null).Result | Should -Be 'WhatIf'
        Test-Path $live | Should -BeFalse
        Test-Path (Get-DGWorkspaceFileStatePath) | Should -BeFalse
    }
    It 'updates a file unchanged here when the configuration changes, keeping a backup' {
        $null = Invoke-DGWorkspaceFile 6>$null
        Set-Content $srcFile 'version 2'; Install-TestSourceConfig $src
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'Update'
        (Invoke-DGWorkspaceFile 6>$null).Result | Should -Be 'Applied'
        (Get-Content $live -Raw).Trim() | Should -Be 'version 2'
        @(Get-ChildItem (Join-Path $env:DG_HOME 'backups\workspaces') -Filter 'acme-CLAUDE.md-*').Count | Should -Be 1
    }
    It 'keeps an edit made here, and -Capture sends it to the configuration checkout' {
        $null = Invoke-DGWorkspaceFile 6>$null
        Set-Content $live 'edited here'
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'ChangedHere'
        (Invoke-DGWorkspaceFile 6>$null).Result | Should -Be 'Kept'
        (Get-Content $live -Raw).Trim() | Should -Be 'edited here'
        (Invoke-DGDoctor -PassThru -SkipIdentity 6>$null | Where-Object Check -eq 'acme workspace files').Remedy | Should -Be 'dg-ws-files acme -Capture, then commit the configuration'

        (Invoke-DGWorkspaceFile -Capture 6>$null).Result | Should -Be 'Captured'
        (Get-Content $srcFile -Raw).Trim() | Should -Be 'edited here'
        # Captured but not installed: nothing is applied back over the edit.
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'NotInstalled'
        (Invoke-DGWorkspaceFile 6>$null).Result | Should -Be 'Skipped'
        (Get-Content $live -Raw).Trim() | Should -Be 'edited here'
        Install-TestSourceConfig $src
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'InSync'
    }
    It 'does not apply a version that is only in the configuration checkout' {
        $null = Invoke-DGWorkspaceFile 6>$null
        Set-Content $srcFile 'pulled, not installed'
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'NotInstalled'
        $null = Invoke-DGWorkspaceFile 6>$null
        Get-Content $live -Raw | Should -Be (Get-Content $installed -Raw)
    }
    It 'keeps a file that was here before, until -Capture or -Force' {
        Set-Content $live 'already here'
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'Differs'
        (Invoke-DGWorkspaceFile 6>$null).Result | Should -Be 'Kept'
        (Invoke-DGWorkspaceFile -Force 6>$null).Result | Should -Be 'Applied'
        Get-Content $live -Raw | Should -Be (Get-Content $installed -Raw)
        @(Get-ChildItem (Join-Path $env:DG_HOME 'backups\workspaces')).Count | Should -Be 1
    }
    It 'a conflict needs -Force in either direction' {
        $null = Invoke-DGWorkspaceFile 6>$null
        Set-Content $live 'mine'
        Set-Content $srcFile 'theirs'; Install-TestSourceConfig $src
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'Conflict'
        (Invoke-DGWorkspaceFile 6>$null).Result | Should -Be 'Kept'
        (Invoke-DGWorkspaceFile -Capture 6>$null).Result | Should -Be 'Kept'
        (Invoke-DGWorkspaceFile -Capture -Force 6>$null).Result | Should -Be 'Captured'
        (Get-Content $srcFile -Raw).Trim() | Should -Be 'mine'
    }
    It 'recreates a file deleted here' {
        $null = Invoke-DGWorkspaceFile 6>$null
        Remove-Item $live
        (Get-DGWorkspaceFilePlan).Detail | Should -Be 'deleted here since it was applied'
        (Invoke-DGWorkspaceFile 6>$null).Result | Should -Be 'Applied'
    }
    It 'forgets a file removed from the definition and leaves it in place' {
        $null = Invoke-DGWorkspaceFile 6>$null
        Set-TestDefinition { param($d) $d.files = @() }
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'Release'
        (Invoke-DGWorkspaceFile 6>$null).Result | Should -Be 'Released'
        Test-Path $live | Should -BeTrue
        Get-DGWorkspaceFilePlan | Should -BeNullOrEmpty
    }
    It 'a declared file not in the configuration yet is captured, never created empty' {
        Set-TestDefinition { param($d) $d.files = @(@{ path = 'CLAUDE.md'; source = 'workspaces/acme/new.md' }) }
        Copy-Item (Join-Path $env:DG_CONFIG_ROOT 'workspaces\acme.json') (Join-Path $src 'workspaces\acme.json') -Force
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'Absent'
        (Test-DGWorkspaceContent | Where-Object Service -eq 'Workspace files').State | Should -Be 'Info'
        (Invoke-DGWorkspaceFile 6>$null).Result | Should -Be 'OK'
        Test-Path $live | Should -BeFalse
        Set-Content $live 'written in that workspace'
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'NotCaptured'
        (Test-DGWorkspaceContent | Where-Object Service -eq 'Workspace files').Summary | Should -Be 'not captured yet: CLAUDE.md'
        (Invoke-DGWorkspaceFile 6>$null).Result | Should -Be 'Kept'
        (Invoke-DGWorkspaceFile -Capture 6>$null).Result | Should -Be 'Captured'
        (Get-Content (Join-Path $src 'assets\workspaces\acme\new.md') -Raw).Trim() | Should -Be 'written in that workspace'
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'NotInstalled'
        Install-TestSourceConfig $src
        (Get-DGWorkspaceFilePlan).Action | Should -Be 'InSync'
    }
    It '-Capture is refused without a configuration checkout' {
        Set-TestDevice @{ configPath = (Join-Path $sb.Root 'nowhere') }
        Set-Content $live 'already here'
        (Invoke-DGWorkspaceFile -Capture 6>$null).Result | Should -Be 'Blocked'
    }
}

Describe 'dg-ws-identity' {
    BeforeEach {
        $script:sb = New-DGTestSandbox
        $script:remote = New-TestRemote $sb 'app'
        Set-TestRepositories @(@{ url = $remote.Url })
        $null = Invoke-DGWorkspaceRepository 6>$null
        $script:repo = Join-Path $sb.WorkspaceRoot 'Acme\app'
    }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'gives repositories in the workspace their email, and no others' {
        (& git -C $repo config user.email) | Should -BeNullOrEmpty
        $i = Set-DGWorkspaceIdentity acme -Email 'me@acme.example'
        $i.State | Should -Be 'Applied'
        (& git -C $repo config user.email) | Should -Be 'me@acme.example'
        (& git -C $remote.Seed config user.email) | Should -BeNullOrEmpty
        Get-Content $env:GIT_CONFIG_GLOBAL -Raw | Should -Match ([regex]::Escape("gitdir/i:$(($sb.WorkspaceRoot -replace '\\', '/'))/Acme/"))
        (Test-DGWorkspaceContent | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'Commit identity' }).State | Should -Be 'OK'
    }
    It 'a repository''s own user.email still wins' {
        $null = Set-DGWorkspaceIdentity acme -Email 'me@acme.example'
        & git -C $repo config user.email 'local@acme.example'
        (& git -C $repo config user.email) | Should -Be 'local@acme.example'
    }
    It 'warns when new clones would have no email at all' {
        $row = Test-DGWorkspaceContent | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'Commit identity' }
        $row.State | Should -Be 'Warn'; $row.Remedy | Should -Be 'dg-ws-identity acme -Email <address>'
        & git config --global user.email 'global@example.test'
        (Test-DGWorkspaceContent | Where-Object { $_.Workspace -eq 'acme' -and $_.Service -eq 'Commit identity' }).State | Should -Be 'Info'
    }
    It '-Apply follows the workspace root to its new place' {
        $null = Set-DGWorkspaceIdentity acme -Email 'me@acme.example'
        $newRoot = Join-Path $sb.Root 'Moved'
        Move-Item $sb.WorkspaceRoot $newRoot
        Set-TestDevice @{ workspaceRoot = $newRoot }
        (Get-DGWorkspaceIdentity -Workspace acme).State | Should -Be 'NotApplied'
        $null = Set-DGWorkspaceIdentity -Apply
        (Get-DGWorkspaceIdentity -Workspace acme).State | Should -Be 'Applied'
        (& git -C (Join-Path $newRoot 'Acme\app') config user.email) | Should -Be 'me@acme.example'
        @(Get-DGGitInclude).Count | Should -Be 1
    }
    It '-Remove takes it away' {
        $null = Set-DGWorkspaceIdentity acme -Email 'me@acme.example' -Name 'Me'
        (& git -C $repo config user.name) | Should -Be 'Me'
        (Set-DGWorkspaceIdentity acme -Remove).State | Should -Be 'None'
        (& git -C $repo config user.email) | Should -BeNullOrEmpty
        @(Get-DGGitInclude).Count | Should -Be 0
    }
    It 'applies the identity from the configuration, the same on every device' {
        Set-TestDefinition { param($d) $d | Add-Member -NotePropertyName git -NotePropertyValue @{ userEmail = 'team@acme.example'; userName = 'Acme Me' } -Force }
        $i = Get-DGWorkspaceIdentity -Workspace acme
        $i.Source | Should -Be 'configuration'; $i.State | Should -Be 'NotApplied'
        (Test-DGWorkspaceContent | Where-Object Service -eq 'Commit identity').Remedy | Should -Be 'dg-ws-identity -Apply'
        $null = Set-DGWorkspaceIdentity -Apply
        (& git -C $repo config user.email) | Should -Be 'team@acme.example'
        (& git -C $repo config user.name) | Should -Be 'Acme Me'
        (Get-DGWorkspaceIdentity -Workspace acme).State | Should -Be 'Applied'
        # Changed in the configuration (pulled from another device): outdated until applied.
        Set-TestDefinition { param($d) $d.git = @{ userEmail = 'new@acme.example' } }
        (Get-DGWorkspaceIdentity -Workspace acme).State | Should -Be 'Outdated'
        $null = Set-DGWorkspaceIdentity -Apply
        (& git -C $repo config user.email) | Should -Be 'new@acme.example'
        (& git -C $repo config user.name) | Should -Be 'Test Person'
        @(Get-DGGitInclude).Count | Should -Be 1
    }
    It 'refuses a device-only email or removal where the configuration sets one' {
        Set-TestDefinition { param($d) $d | Add-Member -NotePropertyName git -NotePropertyValue @{ userEmail = 'team@acme.example' } -Force }
        { Set-DGWorkspaceIdentity acme -Email 'me@acme.example' } | Should -Throw '*from the configuration*'
        { Set-DGWorkspaceIdentity acme -Remove } | Should -Throw '*from the configuration*'
    }
    It 'refuses something that is not an email address' {
        { Set-DGWorkspaceIdentity acme -Email 'not-an-email' } | Should -Throw '*not an email address*'
    }
}

Describe 'dg-sync' {
    BeforeEach {
        $script:sb = New-DGTestSandbox
        $script:engineRemote = New-TestRemote $sb 'engine'
        $script:configRemote = New-TestRemote $sb 'my-config' -Files @{ 'config\README.md' = 'config' }
        $script:engine = Join-Path $sb.Root 'tools\engine'; $script:config = Join-Path $sb.Root 'tools\my-config'
        Invoke-TestGit clone --quiet $engineRemote.Url $engine
        Invoke-TestGit clone --quiet $configRemote.Url $config
        Set-TestDevice @{ sourcePath = $engine; configPath = (Join-Path $config 'config') }
        $script:app = New-TestRemote $sb 'app'
        Set-TestRepositories @(@{ url = $app.Url })
    }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'pulls the engine and configuration, then clones missing repositories' {
        Push-TestCommit $engineRemote; Push-TestCommit $configRemote
        $out = Invoke-DGSync -SkipInstall 6>&1 | Out-String
        $out | Should -Match 'Updated\s+engine'
        $out | Should -Match 'Updated\s+configuration'
        Test-Path (Join-Path $engine 'change.txt') | Should -BeTrue
        Test-Path (Join-Path $config 'change.txt') | Should -BeTrue
        Test-Path (Join-Path $sb.WorkspaceRoot 'Acme\app\README.md') | Should -BeTrue
    }
    It 'leaves a configuration with uncommitted changes alone and says so' {
        Push-TestCommit $configRemote
        Set-Content (Join-Path $config 'config\README.md') 'captured here'
        $out = Invoke-DGSync -SkipInstall 6>&1 | Out-String
        $out | Should -Match 'Skipped\s+configuration: local changes'
        $out | Should -Match 'commit them'
        Test-Path (Join-Path $config 'change.txt') | Should -BeFalse
    }
    It '-Repositories also pulls the workspace repositories' {
        $null = Invoke-DGSync -SkipInstall 6>&1
        Push-TestCommit $app
        $null = Invoke-DGSync -SkipInstall -Repositories 6>&1
        Test-Path (Join-Path $sb.WorkspaceRoot 'Acme\app\change.txt') | Should -BeTrue
    }
    It '-WhatIf changes nothing' {
        Push-TestCommit $engineRemote
        $out = Invoke-DGSync -WhatIf 6>&1 | Out-String
        $out | Should -Match 'WOULD PULL engine'
        $out | Should -Match 'WOULD RUN .*Install\.ps1'
        Test-Path (Join-Path $engine 'change.txt') | Should -BeFalse
        Test-Path (Join-Path $sb.WorkspaceRoot 'Acme\app') | Should -BeFalse
    }
}
