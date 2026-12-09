BeforeDiscovery {
    $script:HasWinPS = Test-Path (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
}

BeforeAll {
    $script:Tool = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\tools\New-SetupAnswerFile.ps1'))
    $script:WinPS = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
}

Describe 'New-SetupAnswerFile' {
    BeforeEach { $script:Out = Join-Path ([System.IO.Path]::GetTempPath()) ('DeviceGuiderTests\unattend-' + [guid]::NewGuid().ToString('N').Substring(0, 10)) }
    AfterEach { Remove-Item -LiteralPath $Out -Recurse -Force -ErrorAction SilentlyContinue }

    It 'is pure ASCII and standalone' {
        @([System.IO.File]::ReadAllBytes($Tool) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
        Get-Content -LiteralPath $Tool -Raw | Should -Not -Match 'Import-Module|DG_HOME|modules[\\/]DeviceGuider'
    }
    It 'writes a local account with the chosen name, the computer name, and nothing about disks' {
        $path = & $Tool -UserName 'Me' -ComputerName 'HOME-DESKTOP' -OutputPath "$Out\" 6>$null
        $path | Should -Be (Join-Path $Out 'autounattend.xml')
        [xml]$x = Get-Content -LiteralPath $path -Raw
        $ns = @{ u = 'urn:schemas-microsoft-com:unattend' }
        (Select-Xml -Xml $x -XPath '//u:LocalAccount/u:Name' -Namespace $ns).Node.InnerText | Should -Be 'Me'
        (Select-Xml -Xml $x -XPath '//u:LocalAccount/u:Group' -Namespace $ns).Node.InnerText | Should -Be 'Administrators'
        (Select-Xml -Xml $x -XPath '//u:ComputerName' -Namespace $ns).Node.InnerText | Should -Be 'HOME-DESKTOP'
        (Select-Xml -Xml $x -XPath '//u:HideOnlineAccountScreens' -Namespace $ns).Node.InnerText | Should -Be 'true'
        (Select-Xml -Xml $x -XPath '//u:AutoLogon/u:LogonCount' -Namespace $ns).Node.InnerText | Should -Be '1'
        @(Select-Xml -Xml $x -XPath "//u:settings[@pass='windowsPE']" -Namespace $ns).Count | Should -Be 0
        @(Select-Xml -Xml $x -XPath '//u:DiskConfiguration' -Namespace $ns).Count | Should -Be 0
    }
    It 'refuses to replace an existing file without -Force' {
        $null = & $Tool -UserName 'Me' -OutputPath "$Out\" 6>$null
        { & $Tool -UserName 'Me' -OutputPath "$Out\" 6>$null } | Should -Throw '*already exists*'
        { $null = & $Tool -UserName 'Other' -OutputPath "$Out\" -Force 6>$null } | Should -Not -Throw
    }
    It 'refuses <Case>' -TestCases @(
        @{ Case = 'an account name with a slash'; Params = @{ UserName = 'a/b' }; Error = '*not a valid local account name*' }
        @{ Case = 'a long account name'; Params = @{ UserName = 'x' * 21 }; Error = '*not a valid local account name*' }
        @{ Case = 'a built-in account'; Params = @{ UserName = 'Administrator' }; Error = '*built-in*' }
        @{ Case = 'a bad computer name'; Params = @{ UserName = 'Me'; ComputerName = 'MY_DESKTOP' }; Error = '*not a valid computer name*' }
    ) {
        param($Params, $Error)
        { & $Tool @Params -OutputPath "$Out\" 6>$null } | Should -Throw $Error
        Test-Path -LiteralPath $Out | Should -BeFalse
    }
    It '-WhatIf writes nothing' {
        $null = & $Tool -UserName 'Me' -OutputPath "$Out\" -WhatIf 6>$null
        Test-Path -LiteralPath $Out | Should -BeFalse
    }
    It 'runs in Windows PowerShell 5.1' -Skip:(-not $HasWinPS) {
        & $WinPS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Tool -UserName 'Me' -OutputPath "$Out\" *> $null
        $LASTEXITCODE | Should -Be 0
        Test-Path -LiteralPath (Join-Path $Out 'autounattend.xml') | Should -BeTrue
    }
}
