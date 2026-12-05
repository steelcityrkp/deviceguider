BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking

    function New-InstallFixture {
        $sb = New-DGTestSandbox -NoDevice
        $env:DG_HOME = $null; $env:DG_CONFIG_ROOT = $null
        # A copy of the engine; the configuration is the sandbox's (it points at the sandbox home).
        $src = Join-Path $sb.Root 'src'
        New-Item -ItemType Directory $src | Out-Null
        foreach ($i in 'Install.ps1', 'VERSION', 'DeviceGuider.Profile.ps1', 'modules', 'operations') { Copy-Item (Join-Path (Get-RepoRoot) $i) $src -Recurse }
        $installRoot = Join-Path $sb.Root 'LocalAppData\DeviceGuider'
        # Pin the mock executable so verification never depends on the real Claude installation.
        New-Item -ItemType Directory $installRoot -Force | Out-Null
        @{ providers = @{ claude = @{ executable = $sb.Mock } } } | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $installRoot 'device.json')
        $profilePath = Join-Path $sb.Root 'Documents\PowerShell\profile.ps1'
        $sb | Add-Member -NotePropertyMembers @{ Src = $src; InstallRoot = $installRoot; ProfilePath = $profilePath } -PassThru
    }
    function Invoke-Install($fx, [hashtable]$Extra = @{}) {
        $p = @{ WorkspaceRoot = $fx.WorkspaceRoot; ConfigPath = $fx.ConfigRoot; InstallRoot = $fx.InstallRoot; ProfilePath = $fx.ProfilePath }
        foreach ($k in $Extra.Keys) { $p[$k] = $Extra[$k] }
        & (Join-Path $fx.Src 'Install.ps1') @p 6>$null
    }
    function Get-BlockCount($path) { ([regex]::Matches((Get-Content $path -Raw), [regex]::Escape('# >>> DeviceGuider >>>'))).Count }
}

Describe 'Install.ps1' {
    BeforeEach { $script:fx = New-InstallFixture }
    AfterEach { Remove-DGTestSandbox $script:fx }

    It 'installs runtime, device profile and profile block, and verifies' {
        Invoke-Install $fx
        $rt = Join-Path $fx.InstallRoot 'runtime'
        Test-Path (Join-Path $rt 'manifest.json') | Should -BeTrue
        Test-Path (Join-Path $rt 'tests') | Should -BeFalse
        $d = Get-Content (Join-Path $fx.InstallRoot 'device.json') -Raw | ConvertFrom-Json
        $d.workspaceRoot | Should -Be $fx.WorkspaceRoot
        $d.providers.claude.executable | Should -Be $fx.Mock   # unknown/existing fields preserved
        Get-BlockCount $fx.ProfilePath | Should -Be 1
        (Get-Content $fx.ProfilePath -Raw) | Should -Match ([regex]::Escape((Join-Path $rt 'DeviceGuider.Profile.ps1')))
    }

    It 'loads from the installed runtime, independent of the source repository' {
        Invoke-Install $fx
        Remove-Item $fx.Src -Recurse -Force
        $out = pwsh -NoProfile -Command ". '$($fx.ProfilePath)'; (Get-Command ws-home, claude-acme, dg-doctor).Name -join ','; (Get-DGRuntimeRoot)"
        $out[0] | Should -Be 'ws-home,claude-acme,dg-doctor'
        $out[1] | Should -Be (Join-Path $fx.InstallRoot 'runtime')
    }

    It 'preserves an existing profile and backs it up' {
        New-Item -ItemType Directory (Split-Path $fx.ProfilePath) -Force | Out-Null
        $mine = "# my profile`r`nSet-Alias ll Get-ChildItem`r`n"
        [IO.File]::WriteAllText($fx.ProfilePath, $mine, [Text.UTF8Encoding]::new($true))
        Invoke-Install $fx
        $text = Get-Content $fx.ProfilePath -Raw
        $text.StartsWith($mine) | Should -BeTrue
        [IO.File]::ReadAllBytes($fx.ProfilePath)[0] | Should -Be 0xEF          # BOM preserved
        @(Get-ChildItem (Join-Path $fx.InstallRoot 'backups') -Filter 'profile-*').Count | Should -Be 1
        (Get-Content (Get-ChildItem (Join-Path $fx.InstallRoot 'backups') -Filter 'profile-*').FullName -Raw) | Should -Be $mine
    }

    It 'is idempotent and keeps the previous runtime for rollback' {
        New-Item -ItemType Directory (Split-Path $fx.ProfilePath) -Force | Out-Null
        Set-Content $fx.ProfilePath '# before'
        Invoke-Install $fx
        $afterFirst = Get-Content $fx.ProfilePath -Raw
        Start-Sleep -Milliseconds 1100   # distinct backup timestamp, if one were (wrongly) made
        Invoke-Install $fx
        Get-Content $fx.ProfilePath -Raw | Should -Be $afterFirst
        Get-BlockCount $fx.ProfilePath | Should -Be 1
        @(Get-ChildItem (Join-Path $fx.InstallRoot 'backups')).Count | Should -Be 1
        Test-Path (Join-Path $fx.InstallRoot 'runtime.previous\manifest.json') | Should -BeTrue
        @(Get-ChildItem $fx.InstallRoot -Directory -Filter 'runtime.staging-*').Count | Should -Be 0
    }

    It 'adopts existing Claude configuration directories untouched and creates missing ones' {
        Set-Content (Join-Path $fx.ClaudeDirs.home '.credentials.json') 'existing-secret'
        Remove-Item $fx.ClaudeDirs.globex -Recurse
        Invoke-Install $fx
        Get-Content (Join-Path $fx.ClaudeDirs.home '.credentials.json') | Should -Be 'existing-secret'
        @(Get-ChildItem $fx.ClaudeDirs.home -Force).Count | Should -Be 1
        Test-Path $fx.ClaudeDirs.globex -PathType Container | Should -BeTrue
    }

    It 'never touches legacy Claude state' {
        New-Item -ItemType Directory $fx.LegacyPaths[0] -Force | Out-Null
        Set-Content (Join-Path $fx.LegacyPaths[0] 'settings.json') 'legacy'
        Set-Content $fx.LegacyPaths[1] 'legacy-json'
        $before = (Get-ChildItem $fx.Home -Recurse -Force -File | Where-Object FullName -like '*\.claude*' | Where-Object FullName -notlike '*\.claude-*' | Get-FileHash).Hash -join ','
        Invoke-Install $fx
        $after = (Get-ChildItem $fx.Home -Recurse -Force -File | Where-Object FullName -like '*\.claude*' | Where-Object FullName -notlike '*\.claude-*' | Get-FileHash).Hash -join ','
        $after | Should -Be $before
    }

    It 'switches workspace root on re-install (another device layout)' {
        Invoke-Install $fx
        $other = Join-Path $fx.Root 'D-Repos'
        Invoke-Install $fx @{ WorkspaceRoot = $other; CreateMissingWorkspaces = $true }
        $d = Get-Content (Join-Path $fx.InstallRoot 'device.json') -Raw | ConvertFrom-Json
        $d.workspaceRoot | Should -Be $other
        $d.previousWorkspaceRoot | Should -Be $fx.WorkspaceRoot
        Test-Path (Join-Path $other 'Acme') | Should -BeTrue
    }

    It 'reuses the recorded workspace root and configuration path when omitted' {
        Invoke-Install $fx
        & (Join-Path $fx.Src 'Install.ps1') -InstallRoot $fx.InstallRoot -ProfilePath $fx.ProfilePath 6>$null
        $d = Get-Content (Join-Path $fx.InstallRoot 'device.json') -Raw | ConvertFrom-Json
        $d.workspaceRoot | Should -Be $fx.WorkspaceRoot
        $d.configPath | Should -Be $fx.ConfigRoot
    }

    It 'requires -ConfigPath on first installation' {
        { & (Join-Path $fx.Src 'Install.ps1') -WorkspaceRoot $fx.WorkspaceRoot -InstallRoot $fx.InstallRoot -ProfilePath $fx.ProfilePath 6>$null } |
            Should -Throw '*specify -ConfigPath*'
    }

    It 'refuses a configuration folder that contains credentials' {
        Set-Content (Join-Path $fx.ConfigRoot 'oops.json') '{"accessToken":"x"}'
        { Invoke-Install $fx } | Should -Throw '*appears to contain credentials*'
        Test-Path (Join-Path $fx.InstallRoot 'runtime') | Should -BeFalse
    }

    It 'installs configuration assets and reports configuration drift' {
        New-Item -ItemType Directory (Join-Path $fx.ConfigRoot 'assets') -Force | Out-Null
        Set-Content (Join-Path $fx.ConfigRoot 'assets\statusline.ps1') 'Write-Output status'
        New-Item -ItemType Directory (Join-Path $fx.ConfigRoot '.git') | Out-Null
        Set-Content (Join-Path $fx.ConfigRoot '.git\HEAD') 'ref'
        Invoke-Install $fx
        Test-Path (Join-Path $fx.InstallRoot 'runtime\config\assets\statusline.ps1') | Should -BeTrue
        Test-Path (Join-Path $fx.InstallRoot 'runtime\config\.git') | Should -BeFalse

        $doctor = { param($r) pwsh -NoProfile -Command "`$env:DG_HOME='$r'; . '$r\runtime\DeviceGuider.Profile.ps1'; (Invoke-DGDoctor -PassThru -SkipIdentity | Where-Object Check -eq 'Source drift').Status" }
        & $doctor $fx.InstallRoot | Should -Be 'OK'
        Set-Content (Join-Path $fx.ConfigRoot 'assets\statusline.ps1') 'Write-Output changed'
        Set-Content (Join-Path $fx.ConfigRoot 'extra.json') '{}'
        & $doctor $fx.InstallRoot | Should -Be 'WARN'
    }

    It 'composes workspace definitions from a configuration layer, with your own sections on top' {
        # A team layer: shared globex and acme definitions in another folder (normally another repository).
        $layer = Join-Path $fx.Root 'team\config'
        New-Item -ItemType Directory (Join-Path $layer 'workspaces') -Force | Out-Null
        $acme = Get-Content (Join-Path $fx.ConfigRoot 'workspaces\acme.json') -Raw | ConvertFrom-Json
        $acme.description = 'Shared by the team'
        $acme | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $layer 'workspaces\acme.json')
        $globex = Get-Content (Join-Path $fx.ConfigRoot 'workspaces\globex.json') -Raw | ConvertFrom-Json
        $globex | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $layer 'workspaces\globex.json')
        # Personally: globex only from the layer; acme overrides just its device section.
        Remove-Item (Join-Path $fx.ConfigRoot 'workspaces\globex.json')
        @{ schemaVersion = 1; workspace = 'acme'; device = @{ items = @(@{ kind = 'winget'; id = 'Mine.Tool' }) } } | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $fx.ConfigRoot 'workspaces\acme.json')
        @{ schemaVersion = 1; layers = @(@{ name = 'team'; path = '..\team\config'; workspaces = @('acme', 'globex') }) } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $fx.ConfigRoot 'layers.json')
        # The fixture's config folder is the sandbox 'config'; the layer path is relative to it.
        Move-Item (Join-Path $fx.Root 'team') (Join-Path $fx.Root 'team-tmp'); New-Item -ItemType Directory (Join-Path $fx.Root 'team') | Out-Null
        Move-Item (Join-Path $fx.Root 'team-tmp\config') (Join-Path $fx.Root 'team\config'); Remove-Item (Join-Path $fx.Root 'team-tmp')

        Invoke-Install $fx
        $rt = Join-Path $fx.InstallRoot 'runtime\config\workspaces'
        $a = Get-Content (Join-Path $rt 'acme.json') -Raw | ConvertFrom-Json
        $a.description | Should -Be 'Shared by the team'
        $a.device.items.id | Should -Be @('Mine.Tool')
        $a.azure.tenantName | Should -Be 'Acme Corp'
        Test-Path (Join-Path $rt 'globex.json') | Should -BeTrue

        $doctor = { param($r, $check) pwsh -NoProfile -Command "`$env:DG_HOME='$r'; . '$r\runtime\DeviceGuider.Profile.ps1'; (Invoke-DGDoctor -PassThru -SkipIdentity | Where-Object Check -eq '$check') | ForEach-Object { `$_.Status + ': ' + `$_.Detail }" }
        & $doctor $fx.InstallRoot 'Source drift' | Should -BeLike 'OK*'
        & $doctor $fx.InstallRoot 'Configuration layer team' | Should -BeLike 'INFO: acme, globex from *team\config*'
        Add-Content (Join-Path $fx.Root 'team\config\workspaces\globex.json') ' '
        & $doctor $fx.InstallRoot 'Source drift' | Should -BeLike 'WARN*globex.json*'
    }

    It 'refuses an invalid configuration layer' -TestCases @(
        @{ Layers = @{ schemaVersion = 1; layers = @(@{ name = 'team'; path = '..\nowhere'; workspaces = @('acme') }) }; Error = '*folder not found*' }
        @{ Layers = @{ schemaVersion = 1; layers = @(@{ name = 'team'; path = '.'; workspaces = @('mars') }) }; Error = '*not in your workspaces.json*' }
        @{ Layers = @{ schemaVersion = 1; layers = @(@{ name = 'Team'; path = '.'; workspaces = @('acme') }) }; Error = '*lowercase*' }
        @{ Layers = @{ schemaVersion = 1; layers = @(@{ name = 'a'; path = '.'; workspaces = @('acme') }, @{ name = 'b'; path = '.'; workspaces = @('acme') }) }; Error = '*two layers*' }
        @{ Layers = @{ schemaVersion = 2 }; Error = '*schemaVersion*' }
    ) {
        param($Layers, $Error)
        $Layers | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $fx.ConfigRoot 'layers.json')
        { Invoke-Install $fx } | Should -Throw $Error
        Test-Path (Join-Path $fx.InstallRoot 'runtime') | Should -BeFalse
    }

    It 'makes no changes with -WhatIf' {
        Invoke-Install $fx @{ WhatIf = $true }
        Test-Path (Join-Path $fx.InstallRoot 'runtime') | Should -BeFalse
        Test-Path $fx.ProfilePath | Should -BeFalse
    }

    It 'refuses a missing workspace root unless asked to create it' {
        { Invoke-Install $fx @{ WorkspaceRoot = (Join-Path $fx.Root 'nope') } } | Should -Throw '*does not exist*'
        Test-Path (Join-Path $fx.InstallRoot 'runtime') | Should -BeFalse
    }

    It 'rejects an invalid configuration before replacing the runtime' {
        Invoke-Install $fx
        $marker = (Get-Content (Join-Path $fx.InstallRoot 'runtime\manifest.json') -Raw | ConvertFrom-Json).installedAt
        $wsFile = Join-Path $fx.ConfigRoot 'workspaces.json'
        (Get-Content $wsFile -Raw) -replace '"acme"', '"home"' | Set-Content $wsFile
        { Invoke-Install $fx } | Should -Throw '*failed validation*'
        (Get-Content (Join-Path $fx.InstallRoot 'runtime\manifest.json') -Raw | ConvertFrom-Json).installedAt | Should -Be $marker
        @(Get-ChildItem $fx.InstallRoot -Directory -Filter 'runtime.staging-*').Count | Should -Be 0
    }

    It 'rolls back to the previous runtime' {
        Invoke-Install $fx
        $first = (Get-Content (Join-Path $fx.InstallRoot 'runtime\manifest.json') -Raw | ConvertFrom-Json).installedAt
        Start-Sleep -Milliseconds 50
        Invoke-Install $fx
        & (Join-Path $fx.Src 'Install.ps1') -Rollback -InstallRoot $fx.InstallRoot 6>$null
        (Get-Content (Join-Path $fx.InstallRoot 'runtime\manifest.json') -Raw | ConvertFrom-Json).installedAt | Should -Be $first
    }

    It 'uninstall removes only the block and the runtime' {
        New-Item -ItemType Directory (Split-Path $fx.ProfilePath) -Force | Out-Null
        Set-Content $fx.ProfilePath '# keep me'
        Invoke-Install $fx
        & (Join-Path $fx.Src 'Install.ps1') -Uninstall -InstallRoot $fx.InstallRoot -ProfilePath $fx.ProfilePath 6>$null
        (Get-Content $fx.ProfilePath -Raw).Trim() | Should -Be '# keep me'
        Test-Path (Join-Path $fx.InstallRoot 'runtime') | Should -BeFalse
        Test-Path (Join-Path $fx.InstallRoot 'device.json') | Should -BeTrue
    }

    It 'refuses to proceed when the profile has duplicate blocks' {
        New-Item -ItemType Directory (Split-Path $fx.ProfilePath) -Force | Out-Null
        $blk = "# >>> DeviceGuider >>>`n# x`n# <<< DeviceGuider <<<"
        Set-Content $fx.ProfilePath "$blk`n$blk"
        { Invoke-Install $fx } | Should -Throw '*duplicate*'
    }
}
