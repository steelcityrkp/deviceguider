BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking
    Import-DGSource
    $script:ClaudeExt = 'fcoeoabgfenejglbffodgkkbkcdhcgfn'

    function Set-EdgeLocalState([hashtable]$Profiles) {
        # $Profiles: folder -> @{ name; user_name }
        $cache = [ordered]@{}
        foreach ($k in $Profiles.Keys) {
            $cache[$k] = $Profiles[$k]
            New-Item -ItemType Directory (Join-Path $sb.EdgeData $k) -Force | Out-Null
        }
        @{ profile = @{ info_cache = $cache } } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $sb.EdgeData 'Local State') -Encoding utf8
    }
    function Get-Rows { @(Test-DGEdgeWorkspace) }
}

Describe 'Edge profiles per workspace' {
    BeforeEach {
        $script:sb = New-DGTestSandbox
        $script:shortcuts = Join-Path $sb.Root 'start-menu'
        Mock -ModuleName DeviceGuider.Browser Get-DGEdgeShortcutDirectory { $script:shortcuts }
        Mock -ModuleName DeviceGuider.Browser Start-DGEdgeProcess { $script:launched = [pscustomobject]@{ Executable = $Executable; Arguments = $ArgumentList } }
        $script:launched = $null
    }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'reads the browser section of a workspace definition' {
        $b = (Get-DGWorkspaceDefinition -Id acme).Browser
        $b.ProfileName | Should -Be 'Acme Corp'
        $b.Extensions[0].Id | Should -Be $ClaudeExt
        $b.Links[0].Url | Should -Be 'https://intranet.acme.example/'
    }
    It 'refuses an invalid browser section' -TestCases @(
        @{ Browser = @{ extensions = @(@{ name = 'X'; id = 'not-an-id' }) }; Error = '*32-letter*' }
        @{ Browser = @{ links = @(@{ name = 'X'; url = 'javascript:alert(1)' }) }; Error = '*http(s)*' }
        @{ Browser = @{ colour = 'blue' }; Error = '*unknown browser setting*' }
    ) {
        param($Browser, $Error)
        $p = Join-Path $sb.ConfigRoot 'workspaces\globex.json'
        $d = Get-Content $p -Raw | ConvertFrom-Json
        $d | Add-Member -NotePropertyName browser -NotePropertyValue $Browser -Force
        $d | ConvertTo-Json -Depth 10 | Set-Content $p -Encoding utf8
        { Get-DGWorkspaceDefinition } | Should -Throw $Error
    }
    It 'refuses two workspaces with the same profile name' {
        $p = Join-Path $sb.ConfigRoot 'workspaces\globex.json'
        $d = Get-Content $p -Raw | ConvertFrom-Json
        $d | Add-Member -NotePropertyName browser -NotePropertyValue @{ profileName = 'acme corp' } -Force
        $d | ConvertTo-Json -Depth 10 | Set-Content $p -Encoding utf8
        { Get-DGWorkspaceDefinition } | Should -Throw '*used by more than one workspace*'
    }
    It 'uses the workspace name when the definition names no profile' {
        $p = Join-Path $sb.ConfigRoot 'workspaces\globex.json'
        $d = Get-Content $p -Raw | ConvertFrom-Json
        $d | Add-Member -NotePropertyName browser -NotePropertyValue @{} -Force
        $d | ConvertTo-Json -Depth 10 | Set-Content $p -Encoding utf8
        (Get-DGWorkspaceDefinition -Id globex).Browser.ProfileName | Should -Be 'Globex'
    }
    It 'builds start links from the definition' {
        $links = @(Get-DGEdgeStartLink -Definition (Get-DGWorkspaceDefinition -Id acme))
        $links.Url | Should -Be @(
            'https://claude.ai/'
            'https://portal.azure.com/#@00000000-0000-0000-0000-00000000aaaa'
            'https://3.basecamp.com/1000001'
            'https://github.com/acme-corp'
            'https://intranet.acme.example/'
        )
    }
    It 'plans without changing anything under -WhatIf' {
        $r = Invoke-DGEdgeProvision -WhatIf
        $r.Action | Should -Be 'WouldCreate'
        Test-Path (Join-Path $sb.EdgeData 'DG-acme') | Should -BeFalse
        Test-Path $shortcuts | Should -BeFalse
    }
    It 'creates a named profile, its start page and a Start menu shortcut' {
        $r = Invoke-DGEdgeProvision
        $r.Action | Should -Be 'Created'
        $prefs = Get-Content (Join-Path $sb.EdgeData 'DG-acme\Preferences') -Raw | ConvertFrom-Json
        $prefs.profile.name | Should -Be 'Acme Corp'
        $html = Get-Content $r.StartPage -Raw
        $html | Should -Match 'portal\.azure\.com/#@00000000-0000-0000-0000-00000000aaaa'
        $html | Should -Match 'Acme intranet'
        $path = Join-Path $shortcuts 'Acme Corp - Edge.lnk'
        Test-Path $path | Should -BeTrue
        $lnk = (New-Object -ComObject WScript.Shell).CreateShortcut($path)
        $lnk.Arguments | Should -BeLike '--profile-directory="DG-acme" "file:///*start-acme.html"'
        Get-DGShortcutAppUserModelId -Path $path | Should -Be 'MSEdge.edgeuserdata.DGacme'
        # Second run: the profile exists and is left alone.
        (Invoke-DGEdgeProvision).Action | Should -Be 'InSync'
    }
    It 'derives the app id Edge gives a profile''s windows' {
        $default = [System.IO.Path]::Join($env:LOCALAPPDATA, 'Microsoft', 'Edge', 'User Data')
        Get-DGEdgeAppUserModelId -UserDataDirectory $default -ProfileDirectory 'Default' | Should -Be 'MSEdge'
        Get-DGEdgeAppUserModelId -UserDataDirectory $default -ProfileDirectory 'DG-acme' | Should -Be 'MSEdge.UserData.DGacme'
        Get-DGEdgeAppUserModelId -UserDataDirectory $default -ProfileDirectory 'Profile 2' | Should -Be 'MSEdge.UserData.Profile2'
    }
    It 'leaves alone a shortcut it did not write' {
        New-Item -ItemType Directory $shortcuts | Out-Null
        $path = Join-Path $shortcuts 'Acme Corp - Edge.lnk'
        $s = (New-Object -ComObject WScript.Shell).CreateShortcut($path); $s.TargetPath = $sb.Mock; $s.Arguments = '--mine'; $s.Save()
        Invoke-DGEdgeProvision -WarningVariable warn -WarningAction SilentlyContinue | Out-Null
        $warn | Should -BeLike '*Left alone*'
        (New-Object -ComObject WScript.Shell).CreateShortcut($path).Arguments | Should -Be '--mine'
    }
    It 'never changes an existing profile' {
        New-Item -ItemType Directory (Join-Path $sb.EdgeData 'DG-acme') | Out-Null
        '{"profile":{"name":"Mine"},"other":1}' | Set-Content (Join-Path $sb.EdgeData 'DG-acme\Preferences') -NoNewline
        (Invoke-DGEdgeProvision).Action | Should -Be 'InSync'
        Get-Content (Join-Path $sb.EdgeData 'DG-acme\Preferences') -Raw | Should -Be '{"profile":{"name":"Mine"},"other":1}'
    }
    It 'escapes link names on the start page' {
        $p = Join-Path $sb.ConfigRoot 'workspaces\acme.json'
        $d = Get-Content $p -Raw | ConvertFrom-Json
        $d.browser.links = @(@{ name = '<b>x</b>'; url = 'https://x.example/?a=1&b=2' })
        $d | ConvertTo-Json -Depth 10 | Set-Content $p -Encoding utf8
        $html = Get-Content (Write-DGEdgeStartPage -EdgeWorkspace (Get-DGEdgeWorkspace -Workspace acme)) -Raw
        $html | Should -Match '&lt;b&gt;x&lt;/b&gt;'
        $html | Should -Match 'a=1&amp;b=2'
    }
    It 'adopts an existing profile by folder or name, once per profile' {
        Set-EdgeLocalState @{ 'Default' = @{ name = 'Profile 1'; user_name = 'someone' }; 'Profile 2' = @{ name = 'Work'; user_name = '' } }
        Set-DGEdgeAdoption acme 'Work'
        (Get-DGEdgeWorkspace -Workspace acme).ProfileDirectory | Should -Be 'Profile 2'
        (Get-DGEdgeWorkspace -Workspace acme).Adopted | Should -BeTrue
        { Set-DGEdgeAdoption acme 'Nope' } | Should -Throw '*was not found*'
        $p = Join-Path $sb.ConfigRoot 'workspaces\globex.json'
        $d = Get-Content $p -Raw | ConvertFrom-Json
        $d | Add-Member -NotePropertyName browser -NotePropertyValue @{} -Force
        $d | ConvertTo-Json -Depth 10 | Set-Content $p -Encoding utf8
        { Set-DGEdgeAdoption globex 'Profile 2' } | Should -Throw "*already belongs to workspace 'acme'*"
    }
    It 'opens the workspace profile at its start page or at given addresses' {
        Initialize-DGEdgeCommands
        edge-acme
        $launched.Executable | Should -Be $sb.Mock
        $launched.Arguments[0] | Should -Be '--profile-directory="DG-acme"'
        $launched.Arguments[1] | Should -BeLike '"file:///*start-acme.html"'
        Test-Path (Join-Path $sb.EdgeData 'DG-acme\Preferences') | Should -BeTrue
        edge-acme https://example.test/a
        $launched.Arguments[1] | Should -Be '"https://example.test/a"'
        Remove-Item function:global:edge-acme
    }
    It 'reports profiles and extensions for dg-map' {
        (Get-Rows | Where-Object Service -eq 'Edge profile').State | Should -Be 'Missing'
        Set-EdgeLocalState @{ 'DG-acme' = @{ name = 'Acme Corp'; user_name = 'someone' } }
        $rows = Get-Rows
        ($rows | Where-Object Service -eq 'Edge profile').Summary | Should -Be 'Acme Corp (Edge sign-in)'
        $ext = $rows | Where-Object Service -eq 'Edge extensions'
        $ext.State | Should -Be 'Missing'
        $ext.Remedy | Should -Be "edge-acme https://microsoftedge.microsoft.com/addons/detail/$ClaudeExt"
        New-Item -ItemType Directory (Join-Path $sb.EdgeData "DG-acme\Extensions\$ClaudeExt") -Force | Out-Null
        (Get-Rows | Where-Object Service -eq 'Edge extensions').State | Should -Be 'OK'
        (Get-DGWorkspaceMap -SkipIdentity | Where-Object Service -eq 'Edge profile').Workspace | Should -Be 'acme'
    }
    It 'flags a profile whose name in Edge differs from the definition' {
        Set-EdgeLocalState @{ 'Default' = @{ name = 'Profile 1'; user_name = '' } }
        Set-DGEdgeAdoption acme Default
        $r = Get-Rows | Where-Object Service -eq 'Edge profile'
        $r.State | Should -Be 'Warn'
        $r.Summary | Should -Be "named 'Profile 1'"
        $r.Remedy | Should -BeLike "edge-acme edge://settings/profiles*'Acme Corp'*"
    }
}
