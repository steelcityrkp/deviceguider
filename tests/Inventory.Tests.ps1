BeforeAll {
    $script:Repo = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    $script:Inventory = Join-Path $Repo 'tools\Inventory.ps1'
    . $Inventory    # functions only; the main block returns when dot-sourced
    $script:Sentinel = 'DGSENTINEL-' + [guid]::NewGuid().ToString('N')

    function New-InvSandbox {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ('DeviceGuiderTests\inv-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        return $root
    }
    function Remove-InvSandbox([string]$Root) {
        if (-not $Root -or -not (Test-Path -LiteralPath $Root)) { return }
        Get-ChildItem -LiteralPath $Root -Recurse -Force -Directory -ErrorAction SilentlyContinue | Where-Object LinkType |
            Sort-Object { $_.FullName.Length } -Descending | ForEach-Object { [System.IO.Directory]::Delete($_.FullName) }
        Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
    }
    function Get-BundleText([string]$Bundle) {
        (Get-ChildItem -LiteralPath $Bundle -File -Recurse | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join "`n"
    }
}

Describe 'Inventory script: standalone constraints' {
    It 'does not depend on the DeviceGuider runtime, modules or profile' {
        $text = Get-Content -LiteralPath $Inventory -Raw
        $text | Should -Not -Match 'modules[\\/]DeviceGuider|DeviceGuider\.Profile|\bGet-DG|\bDG_HOME|\bDG_CONFIG_ROOT'
    }
    It 'is pure ASCII (Windows PowerShell 5.1 reads BOM-less scripts as ANSI)' {
        @([System.IO.File]::ReadAllBytes($Inventory) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }
    It 'parses in Windows PowerShell 5.1' {
        $winps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $cmd = "`$e = `$null; [void][System.Management.Automation.Language.Parser]::ParseFile('$Inventory', [ref]`$null, [ref]`$e); `$e.Count"
        (& $winps -NoProfile -NonInteractive -Command $cmd) | Should -Be '0'
    }
}

Describe 'Inventory arguments' {
    BeforeAll { $script:out = New-InvSandbox }
    AfterAll { Remove-InvSandbox $script:out }
    It 'splits comma-separated sections passed through -File and refuses unknown ones before writing' {
        $winps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $text = (& $winps -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Inventory -Section 'system,Bogus' -OutputPath $out 2>&1) -join "`n"
        $text | Should -Match 'Unknown section\(s\): bogus\.'
        @(Get-ChildItem -LiteralPath $out -Force).Count | Should -Be 0
    }
}

Describe 'Inventory end-to-end (system section only)' -ForEach @(
    @{ Edition = 'PowerShell 7'; Exe = (Join-Path $PSHOME 'pwsh.exe') }
    @{ Edition = 'Windows PowerShell 5.1'; Exe = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') }
) {
    BeforeAll {
        $script:out = New-InvSandbox
        & $Exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Inventory -Section system -OutputPath $out -Zip -ProfileRoot $out *> $null
        $script:bundles = @(Get-ChildItem -LiteralPath $out -Directory)
    }
    AfterAll { Remove-InvSandbox $script:out }

    It 'writes exactly one bundle (and its zip) and nothing else (<Edition>)' {
        $bundles.Count | Should -Be 1
        $bundles[0].Name | Should -Match "^inventory-$($env:COMPUTERNAME)-\d{8}-\d{6}$"
        @(Get-ChildItem -LiteralPath $out -File).Name | Should -Be @("$($bundles[0].Name).zip")
    }
    It 'writes a manifest, the section file and a summary (<Edition>)' {
        $b = $bundles[0].FullName
        @(Get-ChildItem -LiteralPath $b -File | ForEach-Object Name | Sort-Object) | Should -Be @('manifest.json', 'summary.md', 'system.json')
        $m = Get-Content -LiteralPath (Join-Path $b 'manifest.json') -Raw | ConvertFrom-Json
        $m.schemaVersion | Should -Be 1
        @($m.sections).Count | Should -Be 1
        $m.sections[0].status | Should -BeIn 'ok', 'partial'
        $m.sections[0].sha256 | Should -Be (Get-InvFileHash (Join-Path $b 'system.json'))
    }
    It 'writes BOM-less JSON with ISO dates (<Edition>)' {
        $b = $bundles[0].FullName
        foreach ($f in Get-ChildItem -LiteralPath $b -Filter *.json) {
            [System.IO.File]::ReadAllBytes($f.FullName)[0] | Should -Not -Be 0xEF
            [System.IO.File]::ReadAllText($f.FullName) | Should -Not -Match '\\/Date\('
        }
        $s = Get-Content -LiteralPath (Join-Path $b 'system.json') -Raw | ConvertFrom-Json
        $s.data.session.computerName | Should -Be $env:COMPUTERNAME
        "$($s.data.os.installDate)" | Should -Not -BeNullOrEmpty
    }
}

Describe 'Primitives' {
    It 'normalizes dates, enums, nested objects and single-item arrays' {
        $d = ConvertTo-InvData ([ordered]@{ when = [datetime]'2026-01-02T03:04:05'; kind = [System.IO.FileAttributes]::Hidden; list = @(1); obj = [pscustomobject]@{ a = 'x' }; g = [guid]::Empty })
        $d.when | Should -Be '2026-01-02T03:04:05.0000000'
        $d.kind | Should -Be 'Hidden'
        , $d.list | Should -BeOfType [object[]]
        $d.obj.a | Should -Be 'x'
        $d.g | Should -Be '00000000-0000-0000-0000-000000000000'
        (ConvertTo-Json -InputObject $d -Compress) | Should -Match '"list":\[1\]'
    }
    It 'redacts secret-looking environment values but keeps ordinary ones' {
        Protect-InvEnvValue -Name 'MY_API_TOKEN' -Value $Sentinel | Should -Be '<redacted>'
        Protect-InvEnvValue -Name 'GITHUB_PAT' -Value 'ghp_abcdef' | Should -Be '<redacted>'
        Protect-InvEnvValue -Name 'JAVA_HOME' -Value 'C:\Java' | Should -Be 'C:\Java'
    }
    It 'removes e-mail addresses and user= values from free text' {
        Protect-InvText 'MicrosoftAccount:user=someone@example.test' | Should -Be 'MicrosoftAccount:user=<redacted>'
        Protect-InvText 'run --as person@example.test now' | Should -Be 'run --as <email> now'
    }
    It 'captures output and exit codes of commands' {
        $cmd = Join-Path $env:SystemRoot 'System32\cmd.exe'
        $r = Invoke-InvCommand -FilePath $cmd -Arguments '/c', 'echo out & echo err 1>&2 & exit 3'
        $r.exitCode | Should -Be 3
        $r.stdout.Trim() | Should -Be 'out'
        $r.stderr.Trim() | Should -Be 'err'
        $r.timedOut | Should -BeFalse
    }
    It 'kills commands that exceed the timeout' {
        $winps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-InvCommand -FilePath $winps -Arguments '-NoProfile', '-Command', 'Start-Sleep 60' -TimeoutSeconds 2
        $r.timedOut | Should -BeTrue
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 20
    }
    It 'reports a missing executable without throwing' {
        $r = Invoke-InvCommand -FilePath 'C:\nonexistent\nothing.exe'
        $r.error | Should -Not -BeNullOrEmpty
    }
}

Describe 'Section isolation' {
    It 'marks a section partial when a probe fails and keeps the other probes' {
        $r = Invoke-InvSection -Name 't' -Collector { [ordered]@{ good = Invoke-InvProbe 'good' { 1 }; bad = Invoke-InvProbe 'bad' { throw 'boom' } } }
        $r.Status | Should -Be 'partial'
        $r.Data.good | Should -Be 1
        $r.Issues[0].probe | Should -Be 'bad'
        $r.Issues[0].error | Should -Be 'boom'
    }
    It 'marks a section failed when the collector throws' {
        $r = Invoke-InvSection -Name 't' -Collector { throw 'collector broke' }
        $r.Status | Should -Be 'failed'
        $r.Issues[0].error | Should -Be 'collector broke'
    }
    It 'starts each section with a clean issue list' {
        $null = Invoke-InvSection -Name 'a' -Collector { Invoke-InvProbe 'x' { throw 'a' } }
        (Invoke-InvSection -Name 'b' -Collector { 1 }).Status | Should -Be 'ok'
    }
}

Describe 'Folder measurement' {
    BeforeAll {
        $script:root = New-InvSandbox
        $script:data = Join-Path $root 'data'
        $script:elsewhere = Join-Path $root 'elsewhere'
        New-Item -ItemType Directory -Path (Join-Path $data 'sub'), $elsewhere -Force | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $data 'a.bin'), (New-Object byte[] 10))
        [System.IO.File]::WriteAllBytes((Join-Path $data 'sub\b.bin'), (New-Object byte[] 5))
        [System.IO.File]::WriteAllBytes((Join-Path $elsewhere 'big.bin'), (New-Object byte[] 1000))
        New-Item -ItemType Junction -Path (Join-Path $data 'link') -Target $elsewhere | Out-Null
    }
    AfterAll { Remove-InvSandbox $script:root }

    It 'counts files and bytes without following directory links' {
        $m = Measure-InvFolder -Path $data
        $m.files | Should -Be 2
        $m.bytes | Should -Be 15
        $m.directories | Should -Be 1
        $m.linksSkipped | Should -Be 1
        $m.truncated | Should -BeFalse
    }
    It 'reports links and their targets in folder listings' {
        $link = @(Get-InvFolderEntry -Path $data) | Where-Object { $_.name -eq 'link' }
        $link.isLink | Should -BeTrue
        $link.linkTarget | Should -Be $elsewhere
    }
}

Describe 'Credential presence (sandboxed profile)' {
    BeforeAll {
        $script:prof = New-InvSandbox
        New-Item -ItemType Directory -Path (Join-Path $prof '.ssh'), (Join-Path $prof '.aws') -Force | Out-Null
        foreach ($f in '.ssh\id_ed25519', '.ssh\id_ed25519.pub', '.ssh\known_hosts', '.ssh\deploy', '.git-credentials', '.aws\credentials') {
            Set-Content -LiteralPath (Join-Path $prof $f) -Value "secret material $Sentinel"
        }
    }
    AfterAll { Remove-InvSandbox $script:prof }

    It 'reports credential files by presence, flagging plaintext stores' {
        $files = @(Get-InvCredentialFile -ProfileRoot $prof)
        @($files | ForEach-Object { $_.path } | Sort-Object) | Should -Be @('~\.aws\credentials', '~\.git-credentials')
        @($files | Where-Object { $_.plaintextSecretsLikely }).Count | Should -Be 2
    }
    It 'classifies ~/.ssh entries by name only' {
        $ssh = Get-InvSshDirectory -ProfileRoot $prof
        $roles = @{}
        foreach ($e in $ssh.entries) { $roles[$e.name] = $e.role }
        $roles['id_ed25519'] | Should -Be 'private key (likely)'
        $roles['id_ed25519.pub'] | Should -Be 'public key'
        $roles['known_hosts'] | Should -Be 'known hosts'
        $roles['deploy'] | Should -Be 'other'
    }
    It 'never copies credential contents into its output' {
        $json = ConvertTo-Json -Depth 10 -InputObject (ConvertTo-InvData ([ordered]@{ files = @(Get-InvCredentialFile -ProfileRoot $prof); ssh = (Get-InvSshDirectory -ProfileRoot $prof) }))
        $json | Should -Not -Match $Sentinel
    }
    It 'reports an absent ~/.ssh' {
        (Get-InvSshDirectory -ProfileRoot (Join-Path $prof 'nobody')).present | Should -BeFalse
    }
}
