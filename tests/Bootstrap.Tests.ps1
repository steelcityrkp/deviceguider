BeforeDiscovery {
    $script:HasWinPS = Test-Path (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
}

BeforeAll {
    $script:Bootstrap = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\tools\Bootstrap.ps1'))
    $script:WinPS = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
}

Describe 'Bootstrap script: standalone constraints' {
    It 'does not depend on the DeviceGuider runtime or modules (it runs before they exist)' {
        $text = Get-Content -LiteralPath $Bootstrap -Raw
        $text | Should -Not -Match 'Import-Module|modules[\\/]DeviceGuider|\bDG_HOME|\bDG_CONFIG_ROOT'
        # Engine commands only inside the pwsh child that runs after Install.ps1.
        @(Select-String -LiteralPath $Bootstrap -Pattern '\b(Get|Set|Invoke)-DG' | Where-Object { $_.Line -notmatch '\$command = ' }).Count | Should -Be 0
    }
    It 'is pure ASCII (Windows PowerShell 5.1 reads BOM-less scripts as ANSI)' {
        @([System.IO.File]::ReadAllBytes($Bootstrap) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }
    It 'parses in Windows PowerShell 5.1' -Skip:(-not $HasWinPS) {
        $cmd = "`$e = `$null; [void][System.Management.Automation.Language.Parser]::ParseFile('$Bootstrap', [ref]`$null, [ref]`$e); `$e.Count"
        (& $WinPS -NoProfile -NonInteractive -Command $cmd) | Should -Be '0'
    }
}

Describe 'Bootstrap script: -WhatIf' {
    BeforeEach {
        $script:Root = Join-Path ([System.IO.Path]::GetTempPath()) ('DeviceGuiderTests\boot-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
    }
    AfterEach { Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue }

    It 'shows the plan in Windows PowerShell 5.1 and changes nothing' -Skip:(-not $HasWinPS) {
        $out = & $WinPS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Bootstrap -ConfigRepository 'https://example.invalid/me/my-config.git' `
            -WorkspaceRoot (Join-Path $Root 'repos') -ToolsPath (Join-Path $Root 'repos\home') -Roles 'dev' -WhatIf *>&1 | Out-String
        $LASTEXITCODE | Should -Be 0
        $out | Should -Match 'WOULD CLONE https://example.invalid/me/my-config.git'
        $out | Should -Match 'repos\\home\\my-config'
        $out | Should -Match 'repos\\home\\deviceguider'
        $out | Should -Match 'WOULD RUN dg-device-roles dev; dg-device'
        $out | Should -Match 'WOULD RUN dg-ws-repos; dg-ws-files; dg-ws-identity -Apply'
        Test-Path -LiteralPath $Root | Should -BeFalse
    }
    It 'refuses a relative workspace root' {
        { & $Bootstrap -ConfigRepository 'https://example.invalid/c.git' -WorkspaceRoot 'repos' -WhatIf 6>$null } | Should -Throw '*absolute path*'
    }
}
