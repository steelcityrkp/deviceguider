BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force -DisableNameChecking
    Import-DGSource

    function Mock-HealthProbes {
        param(
            [object[]]$Repos = @(),
            [string[]]$OneDrive = @('C:\Users\person\OneDrive'),
            [hashtable]$Known = @{ Desktop = 'C:\Users\person\OneDrive\Desktop'; Documents = 'C:\Users\person\OneDrive\Documents'; Pictures = 'C:\Users\person\OneDrive\Pictures' },
            [object[]]$Folders = @(),
            [string]$BitLocker = 'On'
        )
        $script:FakeRepos = $Repos; $script:FakeOneDrive = $OneDrive; $script:FakeKnown = $Known; $script:FakeFolders = $Folders; $script:FakeBitLocker = $BitLocker
        Mock -ModuleName DeviceGuider.Health Get-DGHealthRepository { @($script:FakeRepos | Where-Object { $_.Path -like "$Path*" }) }
        Mock -ModuleName DeviceGuider.Health Get-DGOneDriveRoot { $script:FakeOneDrive }
        Mock -ModuleName DeviceGuider.Health Get-DGKnownFolder { $script:FakeKnown }
        Mock -ModuleName DeviceGuider.Health Get-DGLooseFolderCandidate { @($script:FakeFolders | ForEach-Object Path) }
        Mock -ModuleName DeviceGuider.Health Get-DGFolderSize { $script:FakeFolders | Where-Object Path -eq $Path }
        Mock -ModuleName DeviceGuider.Health Get-DGBitLockerProtection { $script:FakeBitLocker }
        Mock-UpkeepProbes
    }
    # Phase 2 probes, healthy by default; pass a hashtable to change one reading.
    function Mock-UpkeepProbes([hashtable]$Set = @{}) {
        $script:Up = @{
            Update   = [pscustomobject]@{ LastInstalled = (Get-Date).AddDays(-5); FailedLast30Days = 0; Source = 'Windows Update' }
            Reboot   = $false
            Boot     = (Get-Date).AddDays(-2)
            Volumes  = @([pscustomobject]@{ Drive = 'C:'; SizeGB = 500; FreeGB = 200 })
            Disks    = @([pscustomobject]@{ Name = 'NVMe disk'; Health = 'Healthy' })
            Defender = [pscustomobject]@{ RealTimeProtection = $true; SignatureAgeDays = 0; FullScanAgeDays = 10; Mode = 'Normal' }
            Firewall = @('Domain', 'Private', 'Public' | ForEach-Object { [pscustomobject]@{ Name = $_; Enabled = $true } })
            Events   = [pscustomobject]@{ UnexpectedShutdowns = 0; Crashes = 1; CrashesByApp = @([pscustomobject]@{ App = 'app.exe'; Count = 1 }) }
            Temp     = [pscustomobject]@{ Path = 'C:\Temp'; SizeMB = 300; Newest = (Get-Date); Partial = $false }
            Startup  = @('OneDrive', 'Security notification')
            Battery  = [pscustomobject]@{ DesignMWh = 60000; FullChargeMWh = 55000 }
            Windows  = [pscustomobject]@{ Product = 'Windows 11'; Version = '25H2'; Edition = 'Professional'; Build = 26200 }
            Lifecycle = @([pscustomobject]@{ Product = 'Windows 11'; Version = '25H2'; HomePro = (Get-Date).Date.AddDays(400); Enterprise = (Get-Date).Date.AddDays(700); Estimated = $false })
            Sac      = 'Off'
        }
        foreach ($k in $Set.Keys) { $script:Up[$k] = $Set[$k] }
        Mock -ModuleName DeviceGuider.Health Get-DGUpdateHistory { $script:Up.Update }
        Mock -ModuleName DeviceGuider.Health Get-DGPendingReboot { $script:Up.Reboot }
        Mock -ModuleName DeviceGuider.Health Get-DGLastBoot { $script:Up.Boot }
        Mock -ModuleName DeviceGuider.Health Get-DGVolumeSpace { $script:Up.Volumes }
        Mock -ModuleName DeviceGuider.Health Get-DGPhysicalDiskHealth { $script:Up.Disks }
        Mock -ModuleName DeviceGuider.Health Get-DGDefenderStatus { $script:Up.Defender }
        Mock -ModuleName DeviceGuider.Health Get-DGFirewallProfile { $script:Up.Firewall }
        Mock -ModuleName DeviceGuider.Health Get-DGStabilityEvent { $script:Up.Events }
        Mock -ModuleName DeviceGuider.Health Get-DGTempSize { $script:Up.Temp }
        Mock -ModuleName DeviceGuider.Health Get-DGStartupItem { $script:Up.Startup }
        Mock -ModuleName DeviceGuider.Health Get-DGBatteryCapacity { $script:Up.Battery }
        Mock -ModuleName DeviceGuider.Health Get-DGWindowsVersion { $script:Up.Windows }
        Mock -ModuleName DeviceGuider.Health Get-DGWindowsLifecycle { $script:Up.Lifecycle }
        Mock -ModuleName DeviceGuider.Health Get-DGSmartAppControl { $script:Up.Sac }
    }
    function Get-Check([object[]]$Checks, [string]$Name) { $Checks | Where-Object Check -eq $Name }
    function Confirm-All { Confirm-DGHealthItem -Name RecoveryKey; Confirm-DGHealthItem -Name AccountRecovery; Confirm-DGHealthItem -Name OfflineBackup }
}

Describe 'Device health settings' {
    BeforeEach { $script:sb = New-DGTestSandbox }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'checks no repositories until workspaces are chosen' {
        (Get-DGHealthSetting).RepoWorkspaces.Count | Should -Be 0
        Mock-HealthProbes
        (Get-Check (Get-DGHealthCheck) 'Repositories').Status | Should -Be 'INFO'
        Should -Invoke -ModuleName DeviceGuider.Health Get-DGHealthRepository -Times 0
    }
    It 'records choices in device.json and refuses unknown workspaces' {
        $s = Set-DGHealthSetting -RepoWorkspaces acme -IgnoreLoose (Join-Path $sb.Root 'media') -LooseMinimumMB 500
        $s.RepoWorkspaces | Should -Be @('acme')
        $s.LooseMinimumMB | Should -Be 500
        (Get-Content (Join-Path $sb.DGHome 'device.json') -Raw | ConvertFrom-Json).health.looseIgnore | Should -Be @((Join-Path $sb.Root 'media'))
        { Set-DGHealthSetting -RepoWorkspaces nowhere } | Should -Throw '*Unknown workspace*'
        Set-DGHealthSetting -RepoWorkspaces @() | Select-Object -ExpandProperty RepoWorkspaces | Should -BeNullOrEmpty
    }
    It 'keeps threshold changes in device.json, merged, and 0 restores the default' {
        Set-DGHealthSetting -Threshold @{ TempWarnGB = 20; updateWarnDays = 45 } | Out-Null
        $j = (Get-Content (Join-Path $sb.DGHome 'device.json') -Raw | ConvertFrom-Json).health.thresholds
        $j.tempWarnGB | Should -Be 20
        $j.updateWarnDays | Should -Be 45
        (Get-DGHealthThreshold).TempWarnGB | Should -Be 20
        (Get-DGHealthThreshold).FreeWarnPercent | Should -Be 15
        Set-DGHealthSetting -Threshold @{ tempWarnGB = 0 } -LooseDays 30 | Out-Null
        (Get-DGHealthThreshold).TempWarnGB | Should -Be 10
        (Get-DGHealthThreshold).UpdateWarnDays | Should -Be 45
        { Set-DGHealthSetting -Threshold @{ colour = 1 } } | Should -Throw '*Unknown threshold*'
        { Set-DGHealthSetting -Threshold @{ tempWarnGB = -1 } } | Should -Throw '*positive*'
    }
    It 'applies this device''s thresholds to the checks' {
        Mock-HealthProbes
        Mock-UpkeepProbes @{ Temp = [pscustomobject]@{ Path = 'C:\Temp'; SizeMB = 15000; Newest = (Get-Date); Partial = $false } }
        (Get-Check @(Get-DGStabilityCheck) 'Temp folder').Status | Should -Be 'WARN'
        Set-DGHealthSetting -Threshold @{ tempWarnGB = 20 } | Out-Null
        (Get-Check @(Get-DGStabilityCheck) 'Temp folder').Status | Should -Be 'INFO'
    }
    It 'refuses an unknown health field' {
        $p = Join-Path $sb.DGHome 'device.json'
        $d = Get-Content $p -Raw | ConvertFrom-Json
        $d | Add-Member -NotePropertyName health -NotePropertyValue @{ colour = 1 }
        $d | ConvertTo-Json -Depth 5 | Set-Content $p -Encoding utf8
        { Get-DGHealthSetting } | Should -Throw '*unknown field*'
    }
}

Describe 'Device health checks' {
    BeforeEach { $script:sb = New-DGTestSandbox; Set-DGHealthSetting -RepoWorkspaces acme | Out-Null }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'is ready to reformat when everything is safe and confirmed' {
        Mock-HealthProbes -Repos @([pscustomobject]@{ Name = 'app'; Path = (Join-Path $sb.WorkspaceRoot 'Acme\app'); Changed = 0; Unpushed = 0 })
        Confirm-All
        $c = Get-DGHealthCheck
        @($c | Where-Object Status -in 'WARN', 'FAIL') | Should -BeNullOrEmpty
        (Get-Check $c 'Repositories (acme)').Detail | Should -Be '1 repositories, all pushed'
        (Get-Check $c 'Ready to reformat').Status | Should -Be 'OK'
    }
    It 'names repositories with uncommitted, unpushed or no upstream' {
        $acme = Join-Path $sb.WorkspaceRoot 'Acme'
        Mock-HealthProbes -Repos @(
            [pscustomobject]@{ Name = 'a'; Path = "$acme\a"; Changed = 3; Unpushed = 0 }
            [pscustomobject]@{ Name = 'b'; Path = "$acme\b"; Changed = 0; Unpushed = 2 }
            [pscustomobject]@{ Name = 'c'; Path = "$acme\c"; Changed = 0; Unpushed = -1 }
            [pscustomobject]@{ Name = 'd'; Path = "$acme\d"; Changed = 0; Unpushed = 0 })
        Confirm-All
        $c = Get-DGHealthCheck
        $r = Get-Check $c 'Repositories (acme)'
        $r.Status | Should -Be 'WARN'
        $r.Detail | Should -BeLike '3 of 4 not safe: a (3 uncommitted); b (2 unpushed); c (no upstream)'
        (Get-Check $c 'Ready to reformat').Detail | Should -Be 'no: Repositories (acme)'
    }
    It 'only scans the chosen workspaces' {
        Mock-HealthProbes
        $null = Get-DGHealthCheck
        Should -Invoke -ModuleName DeviceGuider.Health Get-DGHealthRepository -Times 1 -Exactly -ParameterFilter { $Path -eq (Join-Path $sb.WorkspaceRoot 'Acme') }
    }
    It 'warns about known folders outside OneDrive, and when OneDrive is missing' {
        Mock-HealthProbes -Known @{ Desktop = 'C:\Users\person\OneDrive\Desktop'; Documents = 'C:\Users\person\Documents'; Pictures = 'C:\Users\person\Pictures' }
        (Get-Check (Get-DGHealthCheck) 'Known folders').Detail | Should -BeLike 'not in OneDrive: *'
        (Get-Check (Get-DGHealthCheck) 'Known folders').Detail | Should -Not -BeLike '*Desktop*'
        Mock-HealthProbes -OneDrive @()
        (Get-Check (Get-DGHealthCheck) 'Known folders').Detail | Should -BeLike 'OneDrive is not signed in*'
    }
    It 'reports recent, large folders outside backups, and skips ignored, old, small and workspace folders' {
        $now = Get-Date
        $ignored = Join-Path $sb.Root 'ignored'
        Set-DGHealthSetting -IgnoreLoose $ignored | Out-Null
        Mock-HealthProbes -Folders @(
            [pscustomobject]@{ Path = 'C:\Projects'; SizeMB = 2048; Newest = $now.AddDays(-3); Partial = $false }
            [pscustomobject]@{ Path = 'C:\Huge'; SizeMB = 90000; Newest = $now.AddDays(-1); Partial = $true }
            [pscustomobject]@{ Path = 'C:\Old'; SizeMB = 5000; Newest = $now.AddDays(-400); Partial = $false }
            [pscustomobject]@{ Path = 'C:\Small'; SizeMB = 20; Newest = $now; Partial = $false }
            [pscustomobject]@{ Path = $ignored; SizeMB = 5000; Newest = $now; Partial = $false }
            [pscustomobject]@{ Path = $sb.Root; SizeMB = 5000; Newest = $now; Partial = $false })   # contains the workspace root
        $r = Get-Check (Get-DGHealthCheck) 'Loose data'
        $r.Status | Should -Be 'WARN'
        $r.Detail | Should -BeLike '2 folder(s)*C:\Projects (2048 MB*C:\Huge (at least 90000 MB*'
        $r.Detail | Should -Not -BeLike '*C:\Old*'
        $r.Detail | Should -Not -BeLike "*$ignored*"
    }
    It 'reads encryption and needs the recovery key only when encrypted' -TestCases @(
        @{ BitLocker = 'On'; Status = 'OK'; Key = 'WARN' }
        @{ BitLocker = 'Suspended'; Status = 'WARN'; Key = 'WARN' }
        @{ BitLocker = 'Off'; Status = 'WARN'; Key = 'INFO' }
        @{ BitLocker = 'Unknown'; Status = 'INFO'; Key = 'WARN' }
    ) {
        param($BitLocker, $Status, $Key)
        Mock-HealthProbes -BitLocker $BitLocker
        $c = Get-DGHealthCheck
        (Get-Check $c 'Drive encryption (C:)').Status | Should -Be $Status
        (Get-Check $c 'Recovery key saved').Status | Should -Be $Key
    }
    It 'records confirmations as dates only, and warns when they are over a year old' {
        Mock-HealthProbes
        Confirm-DGHealthItem -Name RecoveryKey
        $file = Join-Path $sb.DGHome 'state\health\confirmations.json'
        (Get-Content $file -Raw | ConvertFrom-Json).PSObject.Properties.Name | Should -Be @('RecoveryKey')
        (Get-Check (Get-DGHealthCheck) 'Recovery key saved').Status | Should -Be 'OK'
        (Get-Check (Get-DGHealthCheck) 'Account recovery').Detail | Should -Be 'never confirmed'
        @{ RecoveryKey = (Get-Date).AddDays(-400).ToString('yyyy-MM-dd') } | ConvertTo-Json | Set-Content $file -Encoding utf8
        (Get-Check (Get-DGHealthCheck) 'Recovery key saved').Detail | Should -BeLike '*over a year ago'
        { Confirm-DGHealthItem -Name Password } | Should -Throw '*Unknown confirmation*'
    }
    It 'keeps the verdict independent of encryption being off' {
        Mock-HealthProbes -BitLocker 'Off'
        Confirm-All
        (Get-Check (Get-DGHealthCheck) 'Ready to reformat').Status | Should -Be 'OK'
    }
}

Describe 'Device health upkeep (phase 2)' {
    BeforeEach { $script:sb = New-DGTestSandbox; Mock-HealthProbes }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'reports a healthy device as OK in every upkeep area' {
        Set-DGHealthSetting -SmartAppControl Off | Out-Null
        $c = @(Get-DGUpkeepCheck)
        ($c | Select-Object -ExpandProperty Area -Unique) | Should -Be @('Updates', 'Uptime', 'Disk', 'Security')
        @($c | Where-Object Status -ne 'OK') | Should -BeNullOrEmpty
        (Get-Check $c 'Free space (C:)').Detail | Should -Be '40% free (200 of 500 GB)'
    }
    It 'warns about old updates and failed updates' {
        Mock-UpkeepProbes @{ Update = [pscustomobject]@{ LastInstalled = (Get-Date).AddDays(-50); FailedLast30Days = 2; Source = 'hotfixes' } }
        $c = @(Get-DGUpkeepCheck)
        (Get-Check $c 'Last update').Status | Should -Be 'WARN'
        (Get-Check $c 'Last update').Detail | Should -BeLike '50 day(s) ago*from hotfixes)'
        (Get-Check $c 'Failed updates').Detail | Should -Be '2 failed in 30 days'
    }
    It 'reports no update history as INFO' {
        Mock-UpkeepProbes @{ Update = [pscustomobject]@{ LastInstalled = $null; FailedLast30Days = 0; Source = 'none' } }
        (Get-Check @(Get-DGUpkeepCheck) 'Last update').Status | Should -Be 'INFO'
    }
    It 'warns about a pending restart only after <Days> days up' -TestCases @(
        @{ Days = 1; Status = 'INFO' }
        @{ Days = 5; Status = 'WARN' }
    ) {
        param($Days, $Status)
        Mock-UpkeepProbes @{ Reboot = $true; Boot = (Get-Date).AddDays(-$Days) }
        (Get-Check @(Get-DGUpkeepCheck) 'Restart pending').Status | Should -Be $Status
    }
    It 'notes long uptime' {
        Mock-UpkeepProbes @{ Boot = (Get-Date).AddDays(-20) }
        $r = Get-Check @(Get-DGUpkeepCheck) 'Since restart'
        $r.Status | Should -Be 'INFO'
        $r.Detail | Should -Be '20 days'
    }
    It 'grades free space per volume: <Free> of 100 GB is <Status>' -TestCases @(
        @{ Free = 50; Status = 'OK' }
        @{ Free = 10; Status = 'WARN' }
        @{ Free = 3; Status = 'FAIL' }
    ) {
        param($Free, $Status)
        Mock-UpkeepProbes @{ Volumes = @([pscustomobject]@{ Drive = 'D:'; SizeGB = 100; FreeGB = $Free }) }
        (Get-Check @(Get-DGUpkeepCheck) 'Free space (D:)').Status | Should -Be $Status
    }
    It 'fails on an unhealthy disk and names it' {
        Mock-UpkeepProbes @{ Disks = @([pscustomobject]@{ Name = 'Old SSD'; Health = 'Warning' }, [pscustomobject]@{ Name = 'NVMe'; Health = 'Healthy' }) }
        $r = Get-Check @(Get-DGUpkeepCheck) 'Disk health'
        $r.Status | Should -Be 'FAIL'
        $r.Detail | Should -Be 'Old SSD: Warning'
    }
    It 'grades Defender: real-time off, old definitions, no full scan' {
        Mock-UpkeepProbes @{ Defender = [pscustomobject]@{ RealTimeProtection = $false; SignatureAgeDays = 6; FullScanAgeDays = $null; Mode = 'Normal' } }
        $c = @(Get-DGUpkeepCheck)
        (Get-Check $c 'Real-time protection').Status | Should -Be 'FAIL'
        (Get-Check $c 'Virus definitions').Status | Should -Be 'WARN'
        (Get-Check $c 'Full scan').Detail | Should -Be 'never run'
    }
    It 'reports INFO when Defender is passive or unreadable' {
        Mock-UpkeepProbes @{ Defender = [pscustomobject]@{ RealTimeProtection = $false; SignatureAgeDays = 30; FullScanAgeDays = $null; Mode = 'Passive Mode' } }
        $c = @(Get-DGUpkeepCheck)
        (Get-Check $c 'Antivirus').Status | Should -Be 'INFO'
        Get-Check $c 'Real-time protection' | Should -BeNullOrEmpty
        Mock-UpkeepProbes @{ Defender = $null }
        (Get-Check @(Get-DGUpkeepCheck) 'Antivirus').Detail | Should -BeLike 'Microsoft Defender not readable*'
    }
    It 'fails when a firewall profile is off' {
        Mock-UpkeepProbes @{ Firewall = @([pscustomobject]@{ Name = 'Domain'; Enabled = $true }, [pscustomobject]@{ Name = 'Public'; Enabled = $false }) }
        (Get-Check @(Get-DGUpkeepCheck) 'Firewall').Detail | Should -Be 'off for: Public'
    }
    It 'never lets upkeep block the reformat verdict' {
        Mock-UpkeepProbes @{ Volumes = @([pscustomobject]@{ Drive = 'C:'; SizeGB = 100; FreeGB = 1 }); Firewall = @([pscustomobject]@{ Name = 'Public'; Enabled = $false }) }
        Confirm-All
        $c = Get-DGHealthCheck
        (Get-Check $c 'Free space (C:)').Status | Should -Be 'FAIL'
        (Get-Check $c 'Ready to reformat').Status | Should -Be 'OK'
    }
    It 'counts upkeep issues in the dg-map row' {
        Mock-UpkeepProbes @{ Disks = @([pscustomobject]@{ Name = 'Old SSD'; Health = 'Unhealthy' }) }
        Confirm-All
        dg-health -Record -PassThru | Out-Null
        $row = Test-DGHealthState
        $row.State | Should -Be 'Warn'
        $row.Detail | Should -BeLike '*Disk health*'
    }
}

Describe 'Device health stability, space, startup and battery (phase 3)' {
    BeforeEach { $script:sb = New-DGTestSandbox; Mock-HealthProbes }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'reports a healthy device as OK in every phase 3 area' {
        $c = @(Get-DGStabilityCheck)
        ($c | Select-Object -ExpandProperty Area -Unique) | Should -Be @('Stability', 'Space', 'Startup', 'Battery')
        @($c | Where-Object Status -ne 'OK') | Should -BeNullOrEmpty
        (Get-Check $c 'Battery capacity').Detail | Should -Be '92% of design (55000 of 60000 mWh)'
    }
    It 'warns after more than two unexpected shutdowns, and names repeating crashes' {
        Mock-UpkeepProbes @{ Events = [pscustomobject]@{ UnexpectedShutdowns = 3; Crashes = 9; CrashesByApp = @([pscustomobject]@{ App = 'loop.exe'; Count = 8 }, [pscustomobject]@{ App = 'once.exe'; Count = 1 }) } }
        $c = @(Get-DGStabilityCheck)
        (Get-Check $c 'Unexpected shutdowns').Status | Should -Be 'WARN'
        $r = Get-Check $c 'App crashes'
        $r.Status | Should -Be 'INFO'
        $r.Detail | Should -Be '9 in 30 days; repeated: loop.exe (8)'
    }
    It 'grades the Temp folder: <MB> MB is <Status>' -TestCases @(
        @{ MB = 1000; Status = 'OK' }
        @{ MB = 5000; Status = 'INFO' }
        @{ MB = 23000; Status = 'WARN' }
    ) {
        param($MB, $Status)
        Mock-UpkeepProbes @{ Temp = [pscustomobject]@{ Path = 'C:\Temp'; SizeMB = $MB; Newest = (Get-Date); Partial = $false } }
        (Get-Check @(Get-DGStabilityCheck) 'Temp folder').Status | Should -Be $Status
    }
    It 'notes many startup programs and lists them by name' {
        Mock-UpkeepProbes @{ Startup = @(1..16 | ForEach-Object { "App$_" }) }
        $r = Get-Check @(Get-DGStabilityCheck) 'Startup programs'
        $r.Status | Should -Be 'INFO'
        $r.Detail | Should -BeLike '16: App1, *'
    }
    It 'grades battery capacity, and skips it without a battery' -TestCases @(
        @{ Full = 45000; Status = 'INFO' }
        @{ Full = 30000; Status = 'WARN' }
    ) {
        param($Full, $Status)
        Mock-UpkeepProbes @{ Battery = [pscustomobject]@{ DesignMWh = 60000; FullChargeMWh = $Full } }
        (Get-Check @(Get-DGStabilityCheck) 'Battery capacity').Status | Should -Be $Status
        Mock-UpkeepProbes @{ Battery = $null }
        Get-Check @(Get-DGStabilityCheck) 'Battery capacity' | Should -BeNullOrEmpty
    }
    It 'warns when a dropped program still starts at sign-in, and stays quiet without a drop list' {
        Get-Check @(Get-DGStabilityCheck) 'Dropped but starting' | Should -BeNullOrEmpty
        @{ schemaVersion = 1; roles = @{ base = @{ items = @() } }; drop = @(@{ name = 'Chatty assistant'; match = @('Chatty*') }) } | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $sb.ConfigRoot 'devices.json') -Encoding utf8
        (Get-Check @(Get-DGStabilityCheck) 'Dropped but starting').Status | Should -Be 'OK'
        Mock-UpkeepProbes @{ Startup = @('OneDrive', 'ChattyTray', 'ChattyService') }
        $r = Get-Check @(Get-DGStabilityCheck) 'Dropped but starting'
        $r.Status | Should -Be 'WARN'
        $r.Detail | Should -Be 'Chatty assistant (ChattyTray, ChattyService)'
    }
    It 'never lets phase 3 block the reformat verdict' {
        Mock-UpkeepProbes @{ Events = [pscustomobject]@{ UnexpectedShutdowns = 10; Crashes = 0; CrashesByApp = @() } }
        Confirm-All
        (Get-Check (Get-DGHealthCheck) 'Ready to reformat').Status | Should -Be 'OK'
    }
}

Describe 'Device health elevated readings' {
    BeforeEach {
        $script:sb = New-DGTestSandbox; Mock-HealthProbes
        $script:Reading = [pscustomobject]@{
            bitlocker     = [pscustomobject]@{ volumeStatus = 'FullyEncrypted'; protectionStatus = 'On'; protectors = @('Tpm', 'RecoveryPassword') }
            tpm           = [pscustomobject]@{ present = $true; ready = $true }
            secureBoot    = $true
            disks         = @([pscustomobject]@{ name = 'NVMe disk'; wear = 3; temperature = 38; readErrors = 0 })
            vss           = [pscustomobject]@{ writers = 12; failing = @() }
            restorePoints = [pscustomobject]@{ count = 2; newest = '2026-11-30T10:00:00' }
        }
    }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'reports a healthy reading as OK and never shows key material' {
        $c = @(Get-DGElevatedCheck -Reading $Reading)
        @($c | Where-Object Status -ne 'OK') | Should -BeNullOrEmpty
        (Get-Check $c 'BitLocker detail').Detail | Should -Be 'FullyEncrypted, protection On; protectors: Tpm, RecoveryPassword'
        (Get-Check $c 'Disk reliability (NVMe disk)').Detail | Should -Be 'wear 3%, 38 °C'
        (Get-Check $c 'Restore points').Detail | Should -Be '2; newest 2026-11-30'
    }
    It 'warns without a recovery password, with Secure Boot off and with failing writers' {
        $Reading.bitlocker.protectors = @('Tpm'); $Reading.secureBoot = $false; $Reading.vss.failing = @('System Writer')
        $c = @(Get-DGElevatedCheck -Reading $Reading)
        (Get-Check $c 'BitLocker detail').Status | Should -Be 'WARN'
        (Get-Check $c 'Secure Boot').Status | Should -Be 'WARN'
        (Get-Check $c 'Shadow copy writers').Detail | Should -Be '1 of 12 not stable: System Writer'
    }
    It 'grades SSD wear: <Wear>% is <Status>, and read errors fail' -TestCases @(
        @{ Wear = 85; Status = 'WARN' }
        @{ Wear = 97; Status = 'FAIL' }
    ) {
        param($Wear, $Status)
        $Reading.disks[0].wear = $Wear
        (Get-Check @(Get-DGElevatedCheck -Reading $Reading) 'Disk reliability (NVMe disk)').Status | Should -Be $Status
        $Reading.disks[0].wear = 1; $Reading.disks[0].readErrors = 4
        (Get-Check @(Get-DGElevatedCheck -Reading $Reading) 'Disk reliability (NVMe disk)').Status | Should -Be 'FAIL'
    }
    It 'tolerates missing parts and a declined prompt' {
        $c = @(Get-DGElevatedCheck -Reading ([pscustomobject]@{ secureBoot = $null }))
        (Get-Check $c 'Secure Boot').Status | Should -Be 'INFO'
        (Get-Check $c 'BitLocker detail').Detail | Should -Be 'not readable'
        (Get-Check @(Get-DGElevatedCheck -Reading $null) 'Elevated readings').Status | Should -Be 'INFO'
    }
    It 'adds the readings to dg-health -Elevated, before the verdict, without changing it' {
        Mock -ModuleName DeviceGuider.Health Invoke-DGHealthElevatedReading { $script:Reading }
        Confirm-All
        $Reading.vss.failing = @('System Writer')
        $c = @(Invoke-DGHealth -Elevated -PassThru)
        $c[-1].Check | Should -Be 'Ready to reformat'
        $c[-1].Status | Should -Be 'OK'
        (Get-Check $c 'Shadow copy writers').Status | Should -Be 'WARN'
        Should -Invoke -ModuleName DeviceGuider.Health Invoke-DGHealthElevatedReading -Times 1
    }
    It 'does not ask for elevation without -Elevated' {
        Mock -ModuleName DeviceGuider.Health Invoke-DGHealthElevatedReading { throw 'should not run' }
        $null = Invoke-DGHealth -PassThru
        Should -Invoke -ModuleName DeviceGuider.Health Invoke-DGHealthElevatedReading -Times 0
    }
}

Describe 'Device health v0.16: Windows version, Smart App Control, offline backup' {
    BeforeEach { $script:sb = New-DGTestSandbox; Mock-HealthProbes }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'grades Windows version support: <Days> days left is <Status>' -TestCases @(
        @{ Days = 400; Status = 'OK' }
        @{ Days = 30; Status = 'WARN' }
        @{ Days = -5; Status = 'FAIL' }
    ) {
        param($Days, $Status)
        Mock-UpkeepProbes @{ Lifecycle = @([pscustomobject]@{ Product = 'Windows 11'; Version = '25H2'; HomePro = (Get-Date).Date.AddDays($Days); Enterprise = $null; Estimated = $false }) }
        $r = Get-Check @(Get-DGUpkeepCheck) 'Windows version'
        $r.Status | Should -Be $Status
        $r.Detail | Should -BeLike 'Windows 11 25H2 (Professional)*'
    }
    It 'uses the enterprise date for Enterprise and Education, and says "about" for estimated dates' {
        Mock-UpkeepProbes @{
            Windows   = [pscustomobject]@{ Product = 'Windows 11'; Version = '25H2'; Edition = 'Education'; Build = 26200 }
            Lifecycle = @([pscustomobject]@{ Product = 'Windows 11'; Version = '25H2'; HomePro = (Get-Date).Date.AddDays(-1); Enterprise = (Get-Date).Date.AddDays(300); Estimated = $true })
        }
        $r = Get-Check @(Get-DGUpkeepCheck) 'Windows version'
        $r.Status | Should -Be 'OK'
        $r.Detail | Should -BeLike '*until about *'
    }
    It 'warns when the version or edition is not in the table, and reports INFO when unreadable' {
        Mock-UpkeepProbes @{ Windows = [pscustomobject]@{ Product = 'Windows 11'; Version = '27H2'; Edition = 'Core'; Build = 28000 } }
        (Get-Check @(Get-DGUpkeepCheck) 'Windows version').Detail | Should -BeLike '*not in the lifecycle table'
        Mock-UpkeepProbes @{ Windows = [pscustomobject]@{ Product = 'Windows 11'; Version = '25H2'; Edition = 'EnterpriseS'; Build = 26200 } }
        (Get-Check @(Get-DGUpkeepCheck) 'Windows version').Status | Should -Be 'WARN'
        Mock-UpkeepProbes @{ Windows = $null }
        (Get-Check @(Get-DGUpkeepCheck) 'Windows version').Status | Should -Be 'INFO'
    }
    It 'merges devices.json windowsLifecycle rows over the engine table' {
        $engine = @(Get-DGWindowsLifecycle)
        ($engine | Where-Object { $_.Product -eq 'Windows 11' -and $_.Version -eq '24H2' }).HomePro | Should -Be ([datetime]'2026-10-13')
        @{ schemaVersion = 1; roles = @{ base = @{ items = @() } }; windowsLifecycle = @(
                @{ product = 'Windows 11'; version = '24H2'; homePro = '2026-12-31' }
                @{ product = 'Windows 11'; version = '27H2'; homePro = '2030-10-08'; estimated = $true }) } | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $sb.ConfigRoot 'devices.json') -Encoding utf8
        $all = @(Get-DGWindowsLifecycle)
        $r = $all | Where-Object { $_.Version -eq '24H2' }
        $r.HomePro | Should -Be ([datetime]'2026-12-31')
        $r.Enterprise | Should -Be ([datetime]'2027-10-12')   # kept from the engine row
        ($all | Where-Object { $_.Version -eq '27H2' }).Estimated | Should -BeTrue
        $all.Count | Should -Be ($engine.Count + 1)
    }
    It 'refuses an invalid windowsLifecycle row' -TestCases @(
        @{ Row = @{ product = 'Windows 12'; version = '25H2'; homePro = '2030-01-01' }; Message = '*product*' }
        @{ Row = @{ product = 'Windows 11'; version = 'latest'; homePro = '2030-01-01' }; Message = '*version*' }
        @{ Row = @{ product = 'Windows 11'; version = '25H2'; homePro = 'soon' }; Message = '*date*' }
        @{ Row = @{ product = 'Windows 11'; version = '25H2' }; Message = '*needs homePro or enterprise*' }
        @{ Row = @{ product = 'Windows 11'; version = '25H2'; homePro = '2030-01-01'; ltsc = '2032-01-01' }; Message = '*unknown field*' }
    ) {
        param($Row, $Message)
        @{ schemaVersion = 1; roles = @{ base = @{ items = @() } }; windowsLifecycle = @($Row) } | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $sb.ConfigRoot 'devices.json') -Encoding utf8
        { Test-DGDeviceManifest } | Should -Throw $Message
    }
    It 'reports Smart App Control as information, OK only when it matches the expected state' {
        $r = Get-Check @(Get-DGUpkeepCheck) 'Smart App Control'
        $r.Status | Should -Be 'INFO'
        $r.Remedy | Should -BeLike '*-SmartAppControl Off'
        Set-DGHealthSetting -SmartAppControl off | Out-Null
        (Get-Content (Join-Path $sb.DGHome 'device.json') -Raw | ConvertFrom-Json).health.smartAppControl | Should -BeExactly 'Off'
        (Get-Check @(Get-DGUpkeepCheck) 'Smart App Control').Status | Should -Be 'OK'
        Mock-UpkeepProbes @{ Sac = 'On' }
        $r = Get-Check @(Get-DGUpkeepCheck) 'Smart App Control'
        $r.Status | Should -Be 'INFO'
        $r.Detail | Should -Be 'on; this device expects off'
        Mock-UpkeepProbes @{ Sac = $null }
        (Get-Check @(Get-DGUpkeepCheck) 'Smart App Control').Status | Should -Be 'INFO'
        Set-DGHealthSetting -SmartAppControl '' | Out-Null
        (Get-DGHealthSetting).SmartAppControl | Should -Be ''
    }
    It 'refuses an invalid Smart App Control expectation in device.json' {
        $p = Join-Path $sb.DGHome 'device.json'
        $d = Get-Content $p -Raw | ConvertFrom-Json
        $d | Add-Member -NotePropertyName health -NotePropertyValue ([pscustomobject]@{ smartAppControl = 'Sometimes' }) -Force
        $d | ConvertTo-Json -Depth 6 | Set-Content $p -Encoding utf8
        { Get-DGHealthSetting } | Should -Throw '*smartAppControl must be one of*'
    }
    It 'grades the offline backup by age and never lets it block the verdict' {
        Confirm-DGHealthItem -Name RecoveryKey; Confirm-DGHealthItem -Name AccountRecovery
        $c = Get-DGHealthCheck
        (Get-Check $c 'Offline backup made').Detail | Should -Be 'never confirmed'
        (Get-Check $c 'Ready to reformat').Status | Should -Be 'OK'
        dg-health -Confirmed OfflineBackup
        (Get-Check (Get-DGHealthCheck) 'Offline backup made').Status | Should -Be 'OK'
        $file = Join-Path $sb.DGHome 'state\health\confirmations.json'
        $j = Get-Content $file -Raw | ConvertFrom-Json
        $j.OfflineBackup = (Get-Date).AddDays(-40).ToString('yyyy-MM-dd')
        $j | ConvertTo-Json | Set-Content $file -Encoding utf8
        $r = Get-Check (Get-DGHealthCheck) 'Offline backup made'
        $r.Status | Should -Be 'WARN'
        $r.Detail | Should -BeLike '*40 days ago (over 35)'
        Set-DGHealthSetting -Threshold @{ offlineBackupWarnDays = 45 } | Out-Null
        (Get-Check (Get-DGHealthCheck) 'Offline backup made').Status | Should -Be 'OK'
    }
}

Describe 'Device health snapshots, dg-map and dg-doctor' {
    BeforeEach { $script:sb = New-DGTestSandbox }
    AfterEach { Remove-DGTestSandbox $script:sb }

    It 'shows "not checked yet" before any snapshot' {
        (Test-DGHealthState).Summary | Should -Be 'not checked yet'
        $d = @(& (Get-DGProvider | Where-Object Name -eq 'Health').Doctor)
        ($d | Where-Object Check -eq 'Last check').Status | Should -Be 'INFO'
        ($d | Where-Object Check -eq 'Settings').Detail | Should -BeLike '*none chosen'
    }
    It 'records check results only, and reports them in dg-map' {
        Mock-HealthProbes -BitLocker 'Off'
        dg-health -Record -PassThru | Out-Null
        $snap = Get-DGHealthSnapshot
        $snap | Should -Not -BeNullOrEmpty
        $snap.Checks[0].PSObject.Properties.Name | Should -Be @('area', 'check', 'status', 'detail')
        $row = Test-DGHealthState
        $row.Workspace | Should -Be '(device)'
        $row.State | Should -Be 'Warn'
        $row.Detail | Should -BeLike '*Account recovery*'
        @(Get-DGWorkspaceMap -SkipIdentity | Where-Object Service -eq 'Device health').Count | Should -Be 1
    }
    It 'keeps only the newest 26 snapshots' {
        $dir = Join-Path $sb.DGHome 'state\health\snapshots'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        1..30 | ForEach-Object { @{ schemaVersion = 1; taken = '2026-01-01T00:00:00'; checks = @() } | ConvertTo-Json | Set-Content (Join-Path $dir ('2026-01-{0:d2}-000000.json' -f $_)) }
        Mock-HealthProbes
        $null = Save-DGHealthSnapshot -Checks @(Get-DGHealthCheck)
        @(Get-ChildItem $dir -Filter *.json).Count | Should -Be 26
    }
    It 'warns in dg-map when the newest snapshot is old' {
        $dir = Join-Path $sb.DGHome 'state\health\snapshots'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        @{ schemaVersion = 1; taken = (Get-Date).AddDays(-45).ToString('o'); checks = @(@{ area = 'Verdict'; check = 'Ready to reformat'; status = 'OK'; detail = 'yes' }) } | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $dir '2026-01-01-000000.json')
        (Test-DGHealthState).Summary | Should -Be 'check is old'
    }
    It '-Confirmed records without running the checks; -WhatIf records nothing' {
        Mock-HealthProbes
        dg-health -Confirmed RecoveryKey -WhatIf
        Test-Path (Join-Path $sb.DGHome 'state\health\confirmations.json') | Should -BeFalse
        dg-health -Confirmed RecoveryKey
        (Get-DGHealthConfirmation).ContainsKey('RecoveryKey') | Should -BeTrue
        Should -Invoke -ModuleName DeviceGuider.Health Get-DGBitLockerProtection -Times 0
    }
}
