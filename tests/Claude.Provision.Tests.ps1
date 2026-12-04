BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking
    Import-DGSource

    function Get-SettingsPath($ws) { Join-Path $sb.ClaudeDirs[$ws] 'settings.json' }
    function Read-Settings($ws) { Get-Content (Get-SettingsPath $ws) -Raw | ConvertFrom-Json -DateKind String }
    function Set-Provision($items) {
        $path = Join-Path $sb.ConfigRoot 'claude.json'
        $c = Get-Content $path -Raw | ConvertFrom-Json
        if ($null -eq $items) { $c.PSObject.Properties.Remove('provision') }
        else { $c | Add-Member -NotePropertyName provision -NotePropertyValue @($items) -Force }
        $c | ConvertTo-Json -Depth 20 | Set-Content $path -Encoding utf8
    }
    function New-Item2($id, $envs, $settings) { [pscustomobject]@{ id = $id; environments = $envs; settings = [pscustomobject]$settings } }
    function Invoke-Provision { param([string]$Workspace, [switch]$Force, [switch]$WhatIf) @(Invoke-DGClaudeProvision @PSBoundParameters 6>$null) }
}

Describe 'Claude settings provisioning' {
    BeforeEach { $script:sb = New-DGTestSandbox }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'adds the status line to every environment with the assets path expanded' {
        $r = Invoke-Provision
        @($r | Where-Object Result -eq 'Applied').Count | Should -Be 3
        $assets = (Join-Path $sb.ConfigRoot 'assets').Replace('\', '/')
        foreach ($ws in 'home', 'acme', 'globex') {
            $s = Read-Settings $ws
            $s.statusLine.type | Should -Be 'command'
            $s.statusLine.command | Should -Be "pwsh -NoProfile -File `"$assets/claude/statusline.ps1`""
        }
        (Get-DGClaudeProvisionPlan | Where-Object Action -ne 'InSync') | Should -BeNullOrEmpty
    }

    It 'keeps every other key exactly as written and is idempotent' {
        $original = "{`n  `"model`": `"opus`",`n  `"stamp`": `"2026-01-02T03:04:05Z`",`n  `"permissions`": { `"allow`": [`"Bash(git status)`"] }`n}"
        Set-Content (Get-SettingsPath 'home') $original -NoNewline
        Invoke-Provision -Workspace home | Out-Null
        $text = Get-Content (Get-SettingsPath 'home') -Raw
        $text | Should -Match '"stamp": "2026-01-02T03:04:05Z"'
        $text | Should -Match 'Bash\(git status\)'
        $text.IndexOf('"model"') | Should -BeLessThan $text.IndexOf('"statusLine"')
        $hash = (Get-FileHash (Get-SettingsPath 'home')).Hash
        $r = Invoke-Provision -Workspace home
        $r.Result | Should -Be 'InSync'
        (Get-FileHash (Get-SettingsPath 'home')).Hash | Should -Be $hash
        Test-Path (Join-Path $env:DG_HOME 'backups\claude') | Should -BeTrue
    }

    It 'changes nothing with -WhatIf' {
        $r = Invoke-Provision -WhatIf
        @($r.Result | Select-Object -Unique) | Should -Be @('WhatIf')
        foreach ($ws in 'home', 'acme', 'globex') { Test-Path (Get-SettingsPath $ws) | Should -BeFalse }
        Test-Path (Get-DGClaudeProvisionStatePath) | Should -BeFalse
    }

    It 'adopts a matching value that is already present' {
        Invoke-Provision -Workspace home | Out-Null
        $state = Get-DGClaudeProvisionStatePath
        Remove-Item $state
        $r = Invoke-Provision -Workspace home
        $r.Result | Should -Be 'InSync'
        (Get-DGClaudeProvisionState).environments.home.statusLine.item | Should -Be 'statusline'
    }

    It 'reports a hand-made change as a conflict and overwrites it only with -Force' {
        Invoke-Provision -Workspace acme | Out-Null
        $s = Read-Settings 'acme'; $s.statusLine.command = 'mine.ps1'
        $s | ConvertTo-Json -Depth 5 | Set-Content (Get-SettingsPath 'acme')
        (Get-DGClaudeProvisionPlan -Workspace acme).Action | Should -Be 'Conflict'
        (Invoke-Provision -Workspace acme).Result | Should -Be 'Skipped'
        (Read-Settings 'acme').statusLine.command | Should -Be 'mine.ps1'
        (Invoke-Provision -Workspace acme -Force).Result | Should -Be 'Applied'
        (Read-Settings 'acme').statusLine.command | Should -Not -Be 'mine.ps1'
        @(Get-ChildItem (Join-Path $env:DG_HOME 'backups\claude') -Filter 'acme-settings-*').Count | Should -BeGreaterThan 0
    }

    It 'updates a value it applied when the configuration changes' {
        Invoke-Provision | Out-Null
        Set-Provision @(New-Item2 'statusline' '*' @{ statusLine = [pscustomobject]@{ type = 'command'; command = 'echo new' } })
        $r = Invoke-Provision
        @($r | Where-Object { $_.Action -eq 'Update' -and $_.Result -eq 'Applied' }).Count | Should -Be 3
        (Read-Settings 'globex').statusLine.command | Should -Be 'echo new'
    }

    It 'removes keys it owns when they leave the configuration and releases changed ones' {
        Invoke-Provision | Out-Null
        $s = Read-Settings 'home'; $s.statusLine.command = 'mine.ps1'
        $s | ConvertTo-Json -Depth 5 | Set-Content (Get-SettingsPath 'home')
        Set-Provision $null
        $r = Invoke-Provision
        ($r | Where-Object Workspace -eq 'home').Result | Should -Be 'Released'
        ($r | Where-Object Workspace -eq 'acme').Result | Should -Be 'Applied'
        (Read-Settings 'home').statusLine.command | Should -Be 'mine.ps1'
        $null -eq (Read-Settings 'acme').PSObject.Properties['statusLine'] | Should -BeTrue
        Get-DGClaudeProvisionPlan | Should -BeNullOrEmpty
    }

    It 'targets only the listed environments and expands {configDirectory}' {
        Set-Provision @(New-Item2 'theme' @('acme') @{ theme = 'dark'; outputStyle = '{configDirectory}/x' })
        Invoke-Provision | Out-Null
        (Read-Settings 'acme').theme | Should -Be 'dark'
        (Read-Settings 'acme').outputStyle | Should -Be ($sb.ClaudeDirs['acme'].Replace('\', '/') + '/x')
        Test-Path (Get-SettingsPath 'home') | Should -BeFalse
    }

    It 'leaves an invalid settings.json untouched' {
        Set-Content (Get-SettingsPath 'globex') '{ not json'
        $r = Invoke-Provision
        ($r | Where-Object Workspace -eq 'globex').Result | Should -Be 'Blocked'
        Get-Content (Get-SettingsPath 'globex') -Raw | Should -Match 'not json'
        ($r | Where-Object Workspace -eq 'home').Result | Should -Be 'Applied'
    }

    It 'reports pending, then in-sync settings in dg-doctor' {
        $checks = @(Invoke-DGDoctor -PassThru -SkipIdentity 6>$null | Where-Object Check -like '* settings')
        $checks.Count | Should -Be 3
        @($checks.Status | Select-Object -Unique) | Should -Be @('WARN')
        Invoke-Provision | Out-Null
        $checks = @(Invoke-DGDoctor -PassThru -SkipIdentity 6>$null | Where-Object Check -like '* settings')
        @($checks.Status | Select-Object -Unique) | Should -Be @('OK')
    }

    Context 'definition validation' {
        It 'rejects <Case>' -ForEach @(
            @{ Case = 'an unknown environment'; Items = @(@{ id = 'x'; environments = @('nowhere'); settings = @{ theme = 'dark' } }); Error = '*no Claude environment*' }
            @{ Case = 'a credential setting'; Items = @(@{ id = 'x'; environments = '*'; settings = @{ apiKeyHelper = 'x.sh' } }); Error = '*never provisioned*' }
            @{ Case = 'a guarded variable'; Items = @(@{ id = 'x'; environments = '*'; settings = @{ env = @{ ANTHROPIC_API_KEY = 'x' } } }); Error = '*guarded variable*' }
            @{ Case = 'a missing asset'; Items = @(@{ id = 'x'; environments = '*'; settings = @{ statusLine = @{ type = 'command'; command = 'pwsh -File {assets}/nope.ps1' } } }); Error = '*not in*' }
            @{ Case = 'an asset outside the assets folder'; Items = @(@{ id = 'x'; environments = '*'; settings = @{ statusLine = @{ command = 'pwsh -File {assets}/../claude.json' } } }); Error = '*leaves the assets folder*' }
            @{ Case = 'two items setting one key'; Items = @(@{ id = 'a'; environments = '*'; settings = @{ theme = 'dark' } }, @{ id = 'b'; environments = @('home'); settings = @{ theme = 'light' } }); Error = '*set by both*' }
            @{ Case = 'a missing id'; Items = @(@{ environments = '*'; settings = @{ theme = 'dark' } }); Error = '*id*' }
            @{ Case = 'empty settings'; Items = @(@{ id = 'x'; environments = '*'; settings = @{} }); Error = '*non-empty*' }
        ) {
            Set-Provision @($Items | ForEach-Object { [pscustomobject]$_ } | ConvertTo-Json -Depth 10 -AsArray | ConvertFrom-Json)
            { Get-DGClaudeConfig } | Should -Throw $Error
        }
    }
}
