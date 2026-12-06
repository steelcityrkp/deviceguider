BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking
    Import-DGSource

    function Set-Manifest($Object) { $Object | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $sb.ConfigRoot 'devices.json') -Encoding utf8 }
    function Set-WorkspaceDevice([string]$Workspace, $Device) {
        $p = Join-Path $sb.ConfigRoot "workspaces\$Workspace.json"
        $d = Get-Content $p -Raw | ConvertFrom-Json
        $d | Add-Member -NotePropertyName device -NotePropertyValue $Device -Force
        $d | ConvertTo-Json -Depth 10 | Set-Content $p -Encoding utf8
    }
    function Get-StandardManifest {
        @{
            schemaVersion = 1
            roles         = [ordered]@{
                base = @{ items = @(
                        @{ kind = 'winget'; id = 'Git.Git'; name = 'Git' }
                        @{ kind = 'winget'; id = 'Example.App' }
                        @{ kind = 'command'; id = 'examplecli'; name = 'Example CLI'; installCommand = 'Write-Output install' }
                        @{ kind = 'windows'; id = 'longPaths'; value = $true }
                        @{ kind = 'git'; id = 'init.defaultBranch'; value = 'main' }
                    )
                }
                dev  = @{ items = @(
                        @{ kind = 'winget'; id = 'OpenJS.NodeJS.LTS'; name = 'Node.js' }
                        @{ kind = 'npm'; id = 'azurite' }
                        @{ kind = 'psmodule'; id = 'Pester'; minimumVersion = '5.5.0' }
                    )
                }
            }
        }
    }
    function Mock-DeviceProbes {
        param([string[]]$Winget = @('Git.Git'), $Npm = $null, [bool]$Elevated = $false)
        $script:FakeWinget = [System.Collections.Generic.HashSet[string]]::new([string[]]$Winget, [StringComparer]::OrdinalIgnoreCase)
        $script:FakeNpm = $Npm
        $script:FakeElevated = $Elevated
        $script:Installed = [System.Collections.Generic.List[string]]::new()
        $script:ElevatedCalls = 0
        Mock -ModuleName DeviceGuider.Device Get-DGWingetInstalled { , $script:FakeWinget }
        Mock -ModuleName DeviceGuider.Device Test-DGWingetPackage { $false }
        Mock -ModuleName DeviceGuider.Device Get-DGNpmGlobal { if ($null -eq $script:FakeNpm) { return $null }; , @($script:FakeNpm) }
        Mock -ModuleName DeviceGuider.Device Get-DGDotnetTool { , @() }
        Mock -ModuleName DeviceGuider.Device Test-DGPSModule { $Name -eq 'Pester' }
        Mock -ModuleName DeviceGuider.Device Test-DGCommand { $false }
        Mock -ModuleName DeviceGuider.Device Get-DGWindowsSettingValue { $false }
        Mock -ModuleName DeviceGuider.Device Get-DGGitGlobal { '' }
        Mock -ModuleName DeviceGuider.Device Test-DGElevated { $script:FakeElevated }
        Mock -ModuleName DeviceGuider.Device Update-DGSessionPath { }
        Mock -ModuleName DeviceGuider.Device Install-DGDeviceItem {
            $script:Installed.Add("$($Item.Kind):$($Item.Id)")
            if ($Item.Id -eq 'OpenJS.NodeJS.LTS') { $script:FakeNpm = @() }   # installing Node.js brings npm
            $true
        }
        Mock -ModuleName DeviceGuider.Device Invoke-DGElevatedSetting { $script:ElevatedCalls++; $true }
        $script:FakeUpgradable = @(); $script:Upgraded = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName DeviceGuider.Device Get-DGWingetUpgradable { , [System.Collections.Generic.HashSet[string]]::new([string[]]$script:FakeUpgradable, [StringComparer]::OrdinalIgnoreCase) }
        Mock -ModuleName DeviceGuider.Device Get-DGNpmOutdated { , @() }
        $script:FakePSOutdated = @(); $script:FakeDotnetOutdated = @()
        Mock -ModuleName DeviceGuider.Device Get-DGPSModuleOutdated { , @($script:FakePSOutdated) }
        Mock -ModuleName DeviceGuider.Device Get-DGDotnetToolOutdated { , @($script:FakeDotnetOutdated) }
        Mock -ModuleName DeviceGuider.Device Update-DGDeviceItem { $script:Upgraded.Add($Item.Id); $true }
    }
}

Describe 'Device manifest' {
    BeforeEach { $script:sb = New-DGTestSandbox }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'has an empty base role without devices.json' {
        (Get-DGDeviceManifest).Keys | Should -Be @('base')
        # Only the example acme workspace's own item.
        @(Get-DGDeviceItem).Origin | Should -Be @('ws:acme')
    }
    It 'refuses an invalid item' -TestCases @(
        @{ Item = @{ kind = 'apt'; id = 'x' }; Error = '*kind*' }
        @{ Item = @{ kind = 'winget' }; Error = "*needs an 'id'*" }
        @{ Item = @{ kind = 'winget'; id = 'x'; colour = 1 }; Error = '*unknown field*' }
        @{ Item = @{ kind = 'windows'; id = 'darkMode'; value = $true }; Error = '*not one of*' }
        @{ Item = @{ kind = 'windows'; id = 'longPaths'; value = 'yes' }; Error = '*true or false*' }
        @{ Item = @{ kind = 'git'; id = 'nokey'; value = 'x' }; Error = '*not a git config key*' }
        @{ Item = @{ kind = 'winget'; id = 'x'; source = 'scoop' }; Error = '*winget or msstore*' }
    ) {
        param($Item, $Error)
        Set-Manifest @{ schemaVersion = 1; roles = @{ base = @{ items = @($Item) } } }
        { Test-DGDeviceManifest } | Should -Throw $Error
    }
    It 'refuses an invalid item in a workspace definition' {
        Set-WorkspaceDevice globex @{ items = @(@{ kind = 'winget' }) }
        { Test-DGDeviceManifest } | Should -Throw "*globex.json*needs an 'id'*"
    }
    It 'uses base only until roles are chosen, then base plus the chosen roles, then workspace items' {
        Set-Manifest (Get-StandardManifest)
        Set-WorkspaceDevice globex @{ items = @(@{ kind = 'winget'; id = 'Globex.Tool' }, @{ kind = 'winget'; id = 'git.git' }) }
        (Get-DGDeviceRole).Chosen | Should -BeFalse
        @(Get-DGDeviceItem).Id | Should -Be @('Git.Git', 'Example.App', 'examplecli', 'longPaths', 'init.defaultBranch', 'azurite', 'Globex.Tool')
        Set-DGDeviceRole dev
        (Get-DGDeviceRole).Roles | Should -Be @('base', 'dev')
        (Get-Content (Join-Path $sb.DGHome 'device.json') -Raw | ConvertFrom-Json).roles | Should -Be @('dev')
        $items = @(Get-DGDeviceItem)
        $items.Id | Should -Be @('Git.Git', 'Example.App', 'examplecli', 'longPaths', 'init.defaultBranch', 'OpenJS.NodeJS.LTS', 'azurite', 'Pester', 'Globex.Tool')
        ($items | Where-Object Id -eq 'Git.Git').AlsoFrom | Should -Be @('ws:globex')
        ($items | Where-Object Id -eq 'azurite').Origin | Should -Be 'role:dev'
    }
    It 'applies an item with roles only on devices with one of them' {
        Set-Manifest (Get-StandardManifest)
        Set-WorkspaceDevice globex @{ items = @(
                @{ kind = 'winget'; id = 'Globex.Everyone' }
                @{ kind = 'winget'; id = 'Globex.DevTool'; roles = @('dev') }
            ) }
        @(Get-DGDeviceItem).Id | Should -Not -Contain 'Globex.DevTool'
        @(Get-DGDeviceItem).Id | Should -Contain 'Globex.Everyone'
        Set-DGDeviceRole dev
        @(Get-DGDeviceItem).Id | Should -Contain 'Globex.DevTool'
    }
    It 'never plans an item on the drop list, wherever it comes from' {
        $m = Get-StandardManifest
        $m.drop = @(@{ name = 'Example App'; kind = 'winget'; id = 'example.app'; reason = 'not used' }, @{ name = 'Chatty'; match = @('Chatty*') })
        Set-Manifest $m
        Set-WorkspaceDevice globex @{ items = @(@{ kind = 'winget'; id = 'Example.App' }) }
        @(Get-DGDeviceItem).Id | Should -Not -Contain 'Example.App'
        @(Get-DGDeviceItem).Id | Should -Contain 'Git.Git'
        $d = @(Get-DGDeviceDrop)
        $d.Name | Should -Be @('Example App', 'Chatty')
        $d[1].Match | Should -Be @('Chatty*')
    }
    It 'refuses an invalid drop entry' -TestCases @(
        @{ Entry = @{ kind = 'winget'; id = 'x' }; Error = "*needs a 'name'*" }
        @{ Entry = @{ name = 'X'; kind = 'winget' }; Error = "*both 'kind' and 'id'*" }
        @{ Entry = @{ name = 'X' }; Error = "*or 'match'*" }
        @{ Entry = @{ name = 'X'; kind = 'apt'; id = 'x' }; Error = '*not one of*' }
        @{ Entry = @{ name = 'X'; match = 'X*'; colour = 1 }; Error = '*unknown field*' }
    ) {
        param($Entry, $Error)
        Set-Manifest @{ schemaVersion = 1; roles = @{ base = @{ items = @() } }; drop = @($Entry) }
        { Test-DGDeviceManifest } | Should -Throw $Error
    }
    It 'refuses a role that is not in the manifest' {
        Set-Manifest (Get-StandardManifest)
        { Set-DGDeviceRole gaming } | Should -Throw "*'gaming' is not in devices.json*"
    }
}

Describe 'dg-device' {
    BeforeEach {
        $script:sb = New-DGTestSandbox
        Set-Manifest (Get-StandardManifest)
        Set-DGDeviceRole dev
    }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'plans each item against this device' {
        Mock-DeviceProbes
        $plan = @(Get-DGDevicePlan)
        ($plan | Where-Object Id -eq 'Git.Git').State | Should -Be 'Present'
        ($plan | Where-Object Id -eq 'Example.App').State | Should -Be 'Missing'
        ($plan | Where-Object Id -eq 'examplecli').State | Should -Be 'Missing'
        ($plan | Where-Object Id -eq 'longPaths').State | Should -Be 'NeedsAdmin'
        ($plan | Where-Object Id -eq 'azurite').State | Should -Be 'Blocked'
        ($plan | Where-Object Id -eq 'Pester').State | Should -Be 'Present'
    }
    It 'treats an item marked install:false as a check with its remedy' {
        Set-WorkspaceDevice globex @{ items = @(@{ kind = 'psmodule'; id = 'Org.Tools'; install = $false; remedy = 'Run the org setup.' }) }
        Mock-DeviceProbes
        $p = Get-DGDevicePlan | Where-Object Id -eq 'Org.Tools'
        $p.State | Should -Be 'Check'
        $p.Detail | Should -Be 'Run the org setup.'
    }
    It 'counts an item as present when its detect expression finds it' {
        Set-WorkspaceDevice globex @{ items = @(
                @{ kind = 'winget'; id = 'Globex.Found'; detect = '$true' }
                @{ kind = 'winget'; id = 'Globex.NotFound'; detect = '$false' }
                @{ kind = 'winget'; id = 'Globex.Broken'; detect = 'throw "x"' }
            ) }
        Mock-DeviceProbes
        $plan = @(Get-DGDevicePlan)
        ($plan | Where-Object Id -eq 'Globex.Found').State | Should -Be 'Present'
        ($plan | Where-Object Id -eq 'Globex.NotFound').State | Should -Be 'Missing'
        ($plan | Where-Object Id -eq 'Globex.Broken').State | Should -Be 'Missing'
    }
    It 'changes nothing under -WhatIf' {
        Mock-DeviceProbes
        $r = Invoke-DGDeviceProvision -WhatIf -PassThru
        $Installed.Count | Should -Be 0
        $ElevatedCalls | Should -Be 0
        ($r | Where-Object Name -eq 'Example.App').Result | Should -Be 'WouldInstall'
        ($r | Where-Object Name -eq 'Long paths').Result | Should -Be 'WouldSet'
    }
    It 'installs what is missing in order, npm packages once Node.js is there, admin settings in one step' {
        Mock-DeviceProbes
        $r = Invoke-DGDeviceProvision -PassThru
        $Installed | Should -Be @('winget:Example.App', 'command:examplecli', 'git:init.defaultBranch', 'winget:OpenJS.NodeJS.LTS', 'npm:azurite')
        $ElevatedCalls | Should -Be 1
        ($r | Where-Object Name -eq 'Long paths').Result | Should -Be 'Set'
        ($r | Where-Object Name -eq 'Git').Result | Should -Be 'OK'
        @($r | Where-Object Result -eq 'Failed') | Should -BeNullOrEmpty
    }
    It 'sets admin settings directly when already elevated' {
        Mock-DeviceProbes -Elevated $true
        $r = Invoke-DGDeviceProvision -PassThru
        $ElevatedCalls | Should -Be 0
        $Installed | Should -Contain 'windows:longPaths'
    }
    It 'reports a failed install and carries on' {
        Mock-DeviceProbes
        Mock -ModuleName DeviceGuider.Device Install-DGDeviceItem { if ($Item.Id -eq 'Example.App') { throw 'installer exited 1603' }; $script:Installed.Add($Item.Id); $true }
        $r = Invoke-DGDeviceProvision -PassThru
        ($r | Where-Object Name -eq 'Example.App').Result | Should -Be 'Failed'
        ($r | Where-Object Name -eq 'Example.App').Detail | Should -Be 'installer exited 1603'
        $Installed | Should -Contain 'examplecli'
    }
    It 'gives dg-map one row for the roles and one per workspace' {
        Set-WorkspaceDevice globex @{ items = @(@{ kind = 'winget'; id = 'Git.Git' }) }
        Set-WorkspaceDevice acme @{ items = @(@{ kind = 'winget'; id = 'Acme.Tool' }) }
        Mock-DeviceProbes
        $rows = @(Test-DGDeviceState)
        ($rows | Where-Object Workspace -eq '(device)').State | Should -Be 'Missing'
        ($rows | Where-Object Workspace -eq '(device)').Summary | Should -Be '6 of 8 missing'
        ($rows | Where-Object Workspace -eq 'acme').Detail | Should -BeLike '*missing: Acme.Tool'
        # Git.Git is installed once (base) but still shows under globex, which wants it too.
        ($rows | Where-Object Workspace -eq 'globex').Summary | Should -Be '1 present'
    }
}

Describe 'dg-device -Upgrade and -Export' {
    BeforeEach {
        $script:sb = New-DGTestSandbox
        Set-Manifest (Get-StandardManifest)
        Set-DGDeviceRole dev
    }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'upgrades only present manifest items that have a newer version' {
        Mock-DeviceProbes -Winget @('Git.Git', 'OpenJS.NodeJS.LTS') -Npm @('azurite')
        $script:FakeUpgradable = @('Git.Git', 'Unrelated.App')
        $r = Invoke-DGDeviceProvision -Upgrade -PassThru
        ($r | Where-Object Name -eq 'Git').Result | Should -Be 'Upgraded'
        ($r | Where-Object Name -eq 'Node.js').Result | Should -Be 'OK'
        @($Upgraded) | Should -Be @('Git.Git')
    }
    It 'only shows upgrades under -WhatIf, and never looks for them without -Upgrade' {
        Mock-DeviceProbes
        $script:FakeUpgradable = @('Git.Git')
        ($( Invoke-DGDeviceProvision -Upgrade -WhatIf -PassThru ) | Where-Object Name -eq 'Git').Result | Should -Be 'WouldUpgrade'
        $Upgraded.Count | Should -Be 0
        $null = Invoke-DGDeviceProvision -PassThru
        Should -Invoke -ModuleName DeviceGuider.Device Get-DGWingetUpgradable -Times 1 -Exactly
    }
    It 'upgrades PowerShell modules and .NET tools that have a newer version' {
        $m = Get-StandardManifest
        $m.roles.dev.items += @{ kind = 'dotnettool'; id = 'dotnet-ef' }
        Set-Manifest $m
        Mock-DeviceProbes
        Mock -ModuleName DeviceGuider.Device Get-DGDotnetTool { , @('dotnet-ef') }
        $script:FakePSOutdated = @('Pester'); $script:FakeDotnetOutdated = @('dotnet-ef')
        $r = Invoke-DGDeviceProvision -Upgrade -PassThru
        ($r | Where-Object Name -eq 'Pester').Result | Should -Be 'Upgraded'
        ($r | Where-Object Name -eq 'dotnet-ef').Result | Should -Be 'Upgraded'
        @($Upgraded) | Should -Be @('Pester', 'dotnet-ef')
        Should -Invoke -ModuleName DeviceGuider.Device Get-DGPSModuleOutdated -Times 1 -Exactly -ParameterFilter { @($Name) -contains 'Pester' }
    }
    It 'asks the gallery and nuget.org only under -Upgrade' {
        Mock-DeviceProbes
        $null = Invoke-DGDeviceProvision -PassThru
        Should -Invoke -ModuleName DeviceGuider.Device Get-DGPSModuleOutdated -Times 0
        Should -Invoke -ModuleName DeviceGuider.Device Get-DGDotnetToolOutdated -Times 0
    }
    It 'never upgrades a check-only item' {
        $m = Get-StandardManifest
        $m.roles.base.items[0].install = $false
        Set-Manifest $m
        Mock-DeviceProbes
        $script:FakeUpgradable = @('Git.Git')
        ($(Invoke-DGDeviceProvision -Upgrade -PassThru) | Where-Object Name -eq 'Git').Result | Should -Be 'OK'
        $Upgraded.Count | Should -Be 0
    }
    It 'reads winget upgrade tables' {
        $out = "   - `r   \ `r" + @'
Name                 Id                Version   Available Source
-------------------------------------------------------------------
Git                  Git.Git           2.50.0    2.51.0    winget
Microsoft Azure CLI  Microsoft.AzureCLI 2.70.0   2.71.0    winget
2 upgrades available.
'@
        @(ConvertFrom-DGWingetTable $out) | Should -Contain 'Git.Git'
        @(ConvertFrom-DGWingetTable 'No installed package found matching input criteria.') | Should -BeNullOrEmpty
    }
    It 'exports winget items as a WinGet Configuration file, listing what it cannot export' {
        Mock-DeviceProbes
        $file = Join-Path $sb.Root 'out\device.winget'
        $path = Invoke-DGDeviceProvision -Export $file
        $path | Should -Be $file
        $y = Get-Content $file -Raw
        $y | Should -BeLike '*configurationVersion: 0.2.0*'
        $y | Should -BeLike "*resource: Microsoft.WinGet.DSC/WinGetPackage*id: 'Git.Git'*source: winget*"
        $y | Should -BeLike "*id: 'OpenJS.NodeJS.LTS'*"
        $y | Should -BeLike '*# not exported: command Example CLI*'
        $y | Should -BeLike '*# not exported: npm azurite*'
        Should -Invoke -ModuleName DeviceGuider.Device Get-DGWingetInstalled -Times 0
    }
    It 'writes nothing under -WhatIf' {
        $file = Join-Path $sb.Root 'device.winget'
        Export-DGDeviceConfiguration -Path $file -WhatIf | Out-Null
        Test-Path $file | Should -BeFalse
    }
}
