#Requires -Version 7.2
<#
    DeviceGuider.Health
    Device health.
    Phase 1: would anything be lost if this device were reformatted today, and can its encryption be
    undone safely? (the 'Ready to reformat' verdict)
    Phase 2: upkeep: updates and restarts, uptime, disk space and health, Defender and the firewall.
    Phase 3: stability (unexpected shutdowns, app crashes), Temp size, startup programs, battery.
    v0.16: Windows version support (a lifecycle table, extendable in devices.json 'windowsLifecycle'),
    Smart App Control (informational), and a recurring 'offline backup' confirmation.
    Upkeep (phases 2 and 3) is reported, but never blocks the verdict.

    - dg-health                  runs the checks (read-only; can take a minute: it sizes folders)
    - dg-health -Record          also saves a snapshot (check results only) for dg-map and dg-doctor
    - dg-health -Confirmed <name> records that I confirmed something by hand (RecoveryKey, AccountRecovery,
                                 OfflineBackup); a date, never the secret itself
    - dg-health-config           this device's choices, kept in device.json 'health':
                                 which workspaces' repositories to check, loose-data settings, thresholds,
                                 and the expected Smart App Control state

    Privacy: folder names, sizes and dates only; never file contents, serial numbers or keys.
    Repositories are checked only in the workspaces chosen with dg-health-config (none by default):
    a device may hold workspaces its owner does not want read from here.
#>
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Core\DeviceGuider.Core.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Workspaces\DeviceGuider.Workspaces.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Device\DeviceGuider.Device.psm1')

$script:DGHealthConfirmations = [ordered]@{
    RecoveryKey     = @{ Name = 'Recovery key saved'; Remedy = 'Check the key is in your Microsoft account (aka.ms/myrecoverykey) and saved offline; then: dg-health -Confirmed RecoveryKey' }
    AccountRecovery = @{ Name = 'Account recovery'; Remedy = 'Give each key account a second factor that is not on your phone, and store its recovery codes offline; then: dg-health -Confirmed AccountRecovery' }
    # Recurring: goes stale after the OfflineBackupWarnDays threshold; never blocks the verdict.
    OfflineBackup   = @{ Name = 'Offline backup made'; Remedy = 'Copy your important files to a drive you then disconnect, and check one file opens; then: dg-health -Confirmed OfflineBackup'; WarnDays = 'OfflineBackupWarnDays'; Verdict = $false }
}
$script:DGHealthMaxAgeDays = 365
# Phase 2 thresholds (upkeep).
$script:DGUpkeepThreshold = @{
    UpdateWarnDays = 35; RebootPendingWarnDays = 3; UptimeInfoDays = 14
    FreeWarnPercent = 15; FreeFailPercent = 5; SignatureWarnDays = 3; FullScanInfoDays = 90
    # Phase 3
    ShutdownWarnCount = 2; CrashLoopCount = 5; TempInfoGB = 2; TempWarnGB = 10; StartupInfoCount = 15
    BatteryInfoPercent = 80; BatteryWarnPercent = 60
    # Elevated readings
    SsdWearWarnPercent = 80; SsdWearFailPercent = 95; DiskTempWarnC = 70
    # v0.16
    WindowsSupportWarnDays = 90; OfflineBackupWarnDays = 35
}
# When each Windows version stops getting updates (Microsoft lifecycle pages). homePro: Home and Pro
# editions; enterprise: Enterprise and Education. 'estimated' marks dates not yet on a lifecycle page.
# Configuration can add or correct rows: devices.json 'windowsLifecycle' (same fields).
$script:DGWindowsLifecycle = @(
    @{ product = 'Windows 10'; version = '22H2'; homePro = '2025-10-14'; enterprise = '2025-10-14' }
    @{ product = 'Windows 11'; version = '21H2'; homePro = '2023-10-10'; enterprise = '2024-10-08' }
    @{ product = 'Windows 11'; version = '22H2'; homePro = '2024-10-08'; enterprise = '2025-10-14' }
    @{ product = 'Windows 11'; version = '23H2'; homePro = '2025-11-11'; enterprise = '2026-11-10' }
    @{ product = 'Windows 11'; version = '24H2'; homePro = '2026-10-13'; enterprise = '2027-10-12' }
    @{ product = 'Windows 11'; version = '25H2'; homePro = '2027-10-12'; enterprise = '2028-10-10' }
    @{ product = 'Windows 11'; version = '26H1'; homePro = '2028-03-14' }
    @{ product = 'Windows 11'; version = '26H2'; homePro = '2028-10-10'; enterprise = '2029-10-09'; estimated = $true }
)
$script:DGSmartAppControlStates = 'On', 'Off', 'Evaluation'
$script:DGHealthSnapshotsKept = 26
# Top-level folders of the system drive that are not personal data.
$script:DGSystemFolders = 'Windows', 'Windows.old', 'Program Files', 'Program Files (x86)', 'ProgramData', 'Users', 'Documents and Settings',
'Recovery', 'PerfLogs', 'System Volume Information', 'Config.Msi', 'MSOCache', 'OneDriveTemp', 'Intel', 'AMD', 'NVIDIA', 'Drivers',
'XboxGames', 'inetpub', 'ESD', 'Windows10Upgrade'
# Profile folders covered elsewhere (known folders) or not personal data.
$script:DGProfileSkip = 'AppData', 'Desktop', 'Documents', 'Pictures', 'Searches', 'Links', 'Contacts', 'Favorites', '3D Objects'

#region Settings

function Get-DGHealthSetting {
    <# This device's health choices (device.json 'health'), with defaults. #>
    [CmdletBinding()] param()
    $h = $null; try { $h = Get-DGDeviceSetting -Name 'health' } catch { }
    $get = { param($n, $default) if ($h -and $null -ne $h.PSObject.Properties[$n] -and $null -ne $h.$n) { $h.$n } else { $default } }
    $s = [pscustomobject]@{
        RepoWorkspaces = @(& $get 'repoWorkspaces' @() | ForEach-Object { [string]$_ })
        LooseIgnore    = @(& $get 'looseIgnore' @() | ForEach-Object { [string]$_ })
        LooseMinimumMB = [int](& $get 'looseMinimumMB' 100)
        LooseDays      = [int](& $get 'looseDays' 90)
        Thresholds     = [ordered]@{}
        SmartAppControl = [string](& $get 'smartAppControl' '')
    }
    if ($h) {
        foreach ($k in @($h.PSObject.Properties | ForEach-Object { $_.Name })) {
            if ($k -notin 'repoWorkspaces', 'looseIgnore', 'looseMinimumMB', 'looseDays', 'thresholds', 'smartAppControl') { throw "Device profile 'health': unknown field '$k'." }
        }
        if ($s.SmartAppControl -and $s.SmartAppControl -notin $script:DGSmartAppControlStates) { throw "Device profile 'health': smartAppControl must be one of $($script:DGSmartAppControlStates -join ', ')." }
        $th = & $get 'thresholds' $null
        foreach ($p in @(if ($th) { $th.PSObject.Properties })) {
            $key = $script:DGUpkeepThreshold.Keys | Where-Object { $_ -eq $p.Name } | Select-Object -First 1   # case-insensitive
            if (-not $key) { throw "Device profile 'health': unknown threshold '$($p.Name)'. Known: $((ConvertTo-DGThresholdName $script:DGUpkeepThreshold.Keys | Sort-Object) -join ', ')." }
            $v = $p.Value -as [double]
            if ($null -eq $v -or $v -le 0) { throw "Device profile 'health': threshold '$($p.Name)' must be a positive number." }
            $s.Thresholds[$key] = $v
        }
    }
    if ($s.LooseMinimumMB -lt 1 -or $s.LooseDays -lt 1) { throw "Device profile 'health': looseMinimumMB and looseDays must be positive." }
    return $s
}

function ConvertTo-DGThresholdName([string[]]$Key) { foreach ($k in $Key) { $k.Substring(0, 1).ToLowerInvariant() + $k.Substring(1) } }

function Get-DGHealthThreshold {
    <# The upkeep thresholds in effect: the defaults, with this device's device.json 'health.thresholds' over them. #>
    [CmdletBinding()] param()
    $t = @{} + $script:DGUpkeepThreshold
    $own = (Get-DGHealthSetting).Thresholds
    foreach ($k in $own.Keys) { $t[$k] = $own[$k] }
    return $t
}

function Set-DGHealthSetting {
    <#
        dg-health-config: this device's health choices, in device.json.
        -RepoWorkspaces rkp       check repositories in these workspaces (replaces the list; @() for none)
        -IgnoreLoose C:\Media     never report these folders as loose data (added to the list)
        -LooseMinimumMB / -LooseDays   what counts as loose data (default: over 100 MB, changed in 90 days)
        -Threshold @{ tempWarnGB = 20 }   change upkeep thresholds (merged; a value of 0 restores the default)
        -SmartAppControl Off      the Smart App Control state this device should have ('' forgets it)
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([AllowEmptyCollection()][string[]]$RepoWorkspaces, [string[]]$IgnoreLoose, [int]$LooseMinimumMB, [int]$LooseDays, [hashtable]$Threshold,
        [ValidateSet('On', 'Off', 'Evaluation', '')][string]$SmartAppControl)
    $path = Get-DGDevicePath
    $device = Read-DGJson -Path $path -Description 'Device profile'
    $current = Get-DGHealthSetting
    $h = [ordered]@{ repoWorkspaces = $current.RepoWorkspaces; looseIgnore = $current.LooseIgnore; looseMinimumMB = $current.LooseMinimumMB; looseDays = $current.LooseDays }
    $sac = if ($PSBoundParameters.ContainsKey('SmartAppControl')) { $script:DGSmartAppControlStates | Where-Object { $_ -eq $SmartAppControl } | Select-Object -First 1 } else { $current.SmartAppControl }
    if ($sac) { $h.smartAppControl = [string]$sac }
    $th = [ordered]@{}
    foreach ($k in $current.Thresholds.Keys) { $th[(ConvertTo-DGThresholdName $k)] = $current.Thresholds[$k] }
    foreach ($k in @(if ($Threshold) { $Threshold.Keys })) {
        $key = $script:DGUpkeepThreshold.Keys | Where-Object { $_ -eq $k } | Select-Object -First 1
        if (-not $key) { throw "Unknown threshold '$k'. Known: $((ConvertTo-DGThresholdName $script:DGUpkeepThreshold.Keys | Sort-Object) -join ', ')." }
        $name = ConvertTo-DGThresholdName $key
        $v = $Threshold[$k] -as [double]
        if ($null -eq $v -or $v -lt 0) { throw "Threshold '$k' must be a positive number (0 restores the default)." }
        if ($v -eq 0) { $th.Remove($name) } else { $th[$name] = $v }
    }
    if ($th.Count) { $h.thresholds = [pscustomobject]$th }
    if ($PSBoundParameters.ContainsKey('RepoWorkspaces')) {
        $known = @(Get-DGWorkspace).Id
        $ids = @($RepoWorkspaces | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
        foreach ($id in $ids) { if ($id -notin $known) { throw "Unknown workspace '$id'. Known workspaces: $($known -join ', ')." } }
        $h.repoWorkspaces = [string[]]$ids
    }
    if ($IgnoreLoose) { $h.looseIgnore = [string[]]@(@($h.looseIgnore) + @($IgnoreLoose | ForEach-Object { [System.IO.Path]::GetFullPath((Expand-DGPath $_)).TrimEnd('\') }) | Select-Object -Unique) }
    if ($PSBoundParameters.ContainsKey('LooseMinimumMB')) { if ($LooseMinimumMB -lt 1) { throw 'LooseMinimumMB must be positive.' }; $h.looseMinimumMB = $LooseMinimumMB }
    if ($PSBoundParameters.ContainsKey('LooseDays')) { if ($LooseDays -lt 1) { throw 'LooseDays must be positive.' }; $h.looseDays = $LooseDays }
    $device | Add-Member -NotePropertyName health -NotePropertyValue ([pscustomobject]$h) -Force
    if ($PSCmdlet.ShouldProcess($path, 'Set health settings')) { Write-DGJson -Path $path -InputObject $device }
    Get-DGHealthSetting
}

#endregion

#region Probes (each separate, so tests can replace them)

function Get-DGHealthRepository {
    <# Git repositories in a folder (the folder itself, and two levels down), with what is not pushed. #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
    $dirs = @(Get-Item -LiteralPath $Path) + @(Get-ChildItem -LiteralPath $Path -Directory -ErrorAction SilentlyContinue) +
    @(Get-ChildItem -LiteralPath $Path -Directory -ErrorAction SilentlyContinue | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Directory -ErrorAction SilentlyContinue })
    foreach ($d in $dirs) {
        if ($d.Name -eq '.git' -or -not (Test-Path -LiteralPath (Join-Path $d.FullName '.git'))) { continue }
        $status = Invoke-DGDeviceTool -Name 'git' -Arguments @('-C', $d.FullName, 'status', '--porcelain')
        if (-not $status.Found) { return }
        $changed = @(($status.Output -split "`r?`n") | Where-Object { $_.Trim() }).Count
        $ahead = Invoke-DGDeviceTool -Name 'git' -Arguments @('-C', $d.FullName, 'rev-list', '--count', '@{u}..HEAD')
        $unpushed = if ($ahead.ExitCode -eq 0) { [int]($ahead.Output.Trim()) } else { -1 }   # -1: no upstream
        [pscustomobject]@{ Name = $d.Name; Path = $d.FullName; Changed = $changed; Unpushed = $unpushed }
    }
}

function Get-DGKnownFolder {
    <# Where Windows keeps Desktop, Documents and Pictures for this user. #>
    [CmdletBinding()] param()
    [ordered]@{
        Desktop   = [Environment]::GetFolderPath('Desktop')
        Documents = [Environment]::GetFolderPath('MyDocuments')
        Pictures  = [Environment]::GetFolderPath('MyPictures')
    }
}

function Get-DGOneDriveRoot {
    <# Local folders of every OneDrive account signed in for this user. #>
    [CmdletBinding()] param()
    $roots = @($env:OneDrive, $env:OneDriveConsumer, $env:OneDriveCommercial)
    $roots += @(Get-ChildItem 'HKCU:\Software\Microsoft\OneDrive\Accounts' -ErrorAction SilentlyContinue | ForEach-Object { $_.GetValue('UserFolder') })
    @($roots | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') } | Select-Object -Unique)
}

function Get-DGFolderSize {
    <# Size and newest change of a folder tree, within a time limit (Partial when it ran out). #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Path, [int]$Seconds = 15)
    $opt = [System.IO.EnumerationOptions]::new()
    $opt.RecurseSubdirectories = $true; $opt.IgnoreInaccessible = $true; $opt.AttributesToSkip = [System.IO.FileAttributes]::ReparsePoint
    $bytes = [long]0; $newest = [datetime]::MinValue; $partial = $false
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        foreach ($f in [System.IO.DirectoryInfo]::new($Path).EnumerateFiles('*', $opt)) {
            $bytes += $f.Length
            if ($f.LastWriteTime -gt $newest) { $newest = $f.LastWriteTime }
            if ($sw.Elapsed.TotalSeconds -gt $Seconds) { $partial = $true; break }
        }
    }
    catch { $partial = $true }
    [pscustomobject]@{ Path = $Path; SizeMB = [math]::Round($bytes / 1MB); Newest = $(if ($newest -eq [datetime]::MinValue) { $null } else { $newest }); Partial = $partial }
}

function Get-DGLooseFolderCandidate {
    <# Top-level folders of the system drive and the profile that could hold personal data outside any backup. #>
    [CmdletBinding()] param()
    $out = [System.Collections.Generic.List[string]]::new()
    $sysRoot = [System.IO.Path]::GetPathRoot($env:SystemRoot)
    foreach ($d in Get-ChildItem -LiteralPath $sysRoot -Directory -Force -ErrorAction SilentlyContinue) {
        if ($d.Name -in $script:DGSystemFolders -or $d.Name.StartsWith('$') -or ($d.Attributes -band [System.IO.FileAttributes]::System) -or $d.LinkType) { continue }
        $out.Add($d.FullName)
    }
    foreach ($d in Get-ChildItem -LiteralPath $HOME -Directory -Force -ErrorAction SilentlyContinue) {
        if ($d.Name -in $script:DGProfileSkip -or $d.Name.StartsWith('.') -or $d.Name -like 'OneDrive*' -or $d.LinkType) { continue }
        $out.Add($d.FullName)
    }
    $out
}

function Get-DGBitLockerProtection {
    <#
        BitLocker state of a drive without administrator rights (the Explorer property): On, Off,
        Encrypting, Decrypting, Suspended, Locked, or Unknown.
    #>
    [CmdletBinding()] param([string]$Drive = $env:SystemDrive)
    try {
        $v = (New-Object -ComObject Shell.Application).NameSpace("$Drive\").Self.ExtendedProperty('System.Volume.BitLockerProtection')
        switch ([int]$v) { 1 { 'On' } 2 { 'Off' } 3 { 'Encrypting' } 4 { 'Decrypting' } 5 { 'Suspended' } 6 { 'Locked' } default { 'Unknown' } }
    }
    catch { 'Unknown' }
}

function Get-DGHealthConfirmation {
    <# Dates I confirmed things by hand: name -> date. #>
    [CmdletBinding()] param()
    $path = Get-DGStatePath -Name 'health\confirmations.json'
    $r = @{}
    if (Test-Path -LiteralPath $path) {
        $j = Read-DGJson -Path $path -Description 'Health confirmations'
        foreach ($p in $j.PSObject.Properties) { $r[$p.Name] = [datetime]$p.Value }
    }
    return $r
}

function Get-DGWindowsVersion {
    <# Product, version (e.g. 25H2), edition id and build, from the registry (no administrator rights), or $null. #>
    [CmdletBinding()] param()
    try {
        $cv = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $p = { param($n) if ($null -ne $cv.PSObject.Properties[$n]) { [string]$cv.$n } else { '' } }
        $build = [int](& $p 'CurrentBuild')
        $version = & $p 'DisplayVersion'; if (-not $version) { $version = & $p 'ReleaseId' }
        [pscustomobject]@{ Product = $(if ($build -ge 22000) { 'Windows 11' } else { 'Windows 10' }); Version = $version; Edition = (& $p 'EditionID'); Build = $build }
    }
    catch { $null }
}

function Get-DGSmartAppControl {
    <# Smart App Control: On, Off or Evaluation (registry, then Defender), or $null when not readable. #>
    [CmdletBinding()] param()
    try {
        $v = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy' -ErrorAction Stop).VerifiedAndReputablePolicyState
        switch ([int]$v) { 0 { return 'Off' } 1 { return 'On' } 2 { return 'Evaluation' } }
    }
    catch { }
    try {
        $m = [string](Get-MpComputerStatus -ErrorAction Stop).SmartAppControlState
        switch ($m) { 'On' { 'On' } 'Off' { 'Off' } 'Eval' { 'Evaluation' } default { $null } }
    }
    catch { $null }
}

function Get-DGWindowsLifecycle {
    <# The lifecycle table in effect: the engine's rows, with devices.json 'windowsLifecycle' rows over them (by product and version). #>
    [CmdletBinding()] param()
    $rows = [ordered]@{}
    $key = { param($r) "$($r.product)|$($r.version)".ToLowerInvariant() }
    foreach ($r in $script:DGWindowsLifecycle) { $rows[(& $key $r)] = [pscustomobject]@{ Product = $r.product; Version = $r.version; HomePro = $(if ($r['homePro']) { [datetime]$r['homePro'] }); Enterprise = $(if ($r['enterprise']) { [datetime]$r['enterprise'] }); Estimated = [bool]$r['estimated'] } }
    $own = @(); try { $own = @(Get-DGDeviceWindowsLifecycle) } catch { }
    foreach ($o in $own) {
        $k = "$($o.Product)|$($o.Version)".ToLowerInvariant()
        $base = $rows[$k]
        $rows[$k] = [pscustomobject]@{
            Product = $o.Product; Version = $o.Version
            HomePro = $(if ($o.HomePro) { $o.HomePro } elseif ($base) { $base.HomePro })
            Enterprise = $(if ($o.Enterprise) { $o.Enterprise } elseif ($base) { $base.Enterprise })
            Estimated = $o.Estimated
        }
    }
    $rows.Values
}

function Get-DGWindowsEditionClass([string]$Edition) {
    <# 'homePro', 'enterprise', or $null for editions with their own lifecycle (LTSC, Server, ...). #>
    if ($Edition -match '^(Core|Professional)') { 'homePro' }
    elseif ($Edition -match '^(Enterprise|Education|IoTEnterprise)' -and $Edition -notmatch '^(EnterpriseS|IoTEnterpriseS)') { 'enterprise' }
    else { $null }
}

# Phase 2 probes: updates, uptime, disk, security. Each returns plain readings (no serial numbers) or
# $null when the reading is unavailable, so the checks can report INFO instead of failing.

function Get-DGUpdateHistory {
    <# Newest installed update and failed updates in the last 30 days (Windows Update history; hotfixes as fallback). #>
    [CmdletBinding()] param()
    $last = $null; $failed = 0; $source = 'none'
    try {
        $searcher = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
        $n = $searcher.GetTotalHistoryCount()
        if ($n -gt 0) {
            $since = (Get-Date).AddDays(-30)
            foreach ($e in $searcher.QueryHistory(0, [math]::Min($n, 200))) {
                if ($e.Operation -ne 1) { continue }   # 1 = installation
                $date = ([datetime]$e.Date).ToLocalTime()
                if ($e.ResultCode -in 2, 3) { if (-not $last -or $date -gt $last) { $last = $date } }   # succeeded (with errors)
                elseif ($e.ResultCode -in 4, 5 -and $date -ge $since) { $failed++ }   # failed, aborted
            }
            $source = 'Windows Update'
        }
    }
    catch { }
    if (-not $last) {
        $hf = @(Get-HotFix -ErrorAction SilentlyContinue | Where-Object { $_.InstalledOn } | Sort-Object InstalledOn -Descending | Select-Object -First 1)
        if ($hf) { $last = [datetime]$hf[0].InstalledOn; $source = 'hotfixes' }
    }
    [pscustomobject]@{ LastInstalled = $last; FailedLast30Days = $failed; Source = $source }
}

function Get-DGPendingReboot {
    <# $true when Windows is waiting for a restart to finish updates or servicing. #>
    [CmdletBinding()] param()
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    foreach ($k in $keys) { if (Test-Path -LiteralPath $k) { return $true } }
    return $false
}

function Get-DGLastBoot {
    <# When Windows last started. #>
    [CmdletBinding()] param()
    try { (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime } catch { $null }
}

function Get-DGVolumeSpace {
    <# Fixed volumes with a drive letter: letter, size and free space in GB. #>
    [CmdletBinding()] param()
    try {
        Get-Volume -ErrorAction Stop | Where-Object { $_.DriveType -eq 'Fixed' -and $_.DriveLetter -and $_.Size -gt 0 } | Sort-Object DriveLetter | ForEach-Object {
            [pscustomobject]@{ Drive = "$($_.DriveLetter):"; SizeGB = [math]::Round($_.Size / 1GB, 1); FreeGB = [math]::Round($_.SizeRemaining / 1GB, 1) }
        }
    }
    catch { }
}

function Get-DGPhysicalDiskHealth {
    <# Physical disks: name and health (Healthy, Warning, Unhealthy). Never the serial number. #>
    [CmdletBinding()] param()
    try { Get-PhysicalDisk -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ Name = [string]$_.FriendlyName; Health = [string]$_.HealthStatus } } } catch { }
}

function Get-DGDefenderStatus {
    <# Microsoft Defender readings, or $null when Defender is unavailable (for example another antivirus is active). #>
    [CmdletBinding()] param()
    try {
        $m = Get-MpComputerStatus -ErrorAction Stop
        [pscustomobject]@{
            RealTimeProtection = [bool]$m.RealTimeProtectionEnabled
            SignatureAgeDays   = [int]$m.AntivirusSignatureAge
            FullScanAgeDays    = $(if ($m.FullScanAge -ge 0 -and $m.FullScanAge -lt 65535) { [int]$m.FullScanAge } else { $null })
            Mode               = [string]$m.AMRunningMode
        }
    }
    catch { $null }
}

# Phase 3 probes: stability, space, startup, battery.

function Get-DGStabilityEvent {
    <# Unexpected shutdowns (Kernel-Power 41) and application crashes (Application Error 1000) in the last N days: counts and app names only. #>
    [CmdletBinding()] param([int]$Days = 30)
    $since = (Get-Date).AddDays(-$Days)
    $shut = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41; StartTime = $since } -ErrorAction SilentlyContinue)
    $crash = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; Id = 1000; StartTime = $since } -ErrorAction SilentlyContinue)
    $byApp = @($crash | Group-Object { try { [string]$_.Properties[0].Value } catch { 'unknown' } } | Sort-Object Count -Descending | ForEach-Object { [pscustomobject]@{ App = $_.Name; Count = $_.Count } })
    [pscustomobject]@{ UnexpectedShutdowns = $shut.Count; Crashes = $crash.Count; CrashesByApp = $byApp }
}

function Get-DGTempSize {
    <# Size of this user's Temp folder (time-limited). #>
    [CmdletBinding()] param()
    if (-not $env:TEMP -or -not (Test-Path -LiteralPath $env:TEMP)) { return $null }
    Get-DGFolderSize -Path $env:TEMP
}

function Get-DGStartupItem {
    <# Programs that start at sign-in: names only (Win32_StartupCommand). #>
    [CmdletBinding()] param()
    try { Get-CimInstance -ClassName Win32_StartupCommand -ErrorAction Stop | ForEach-Object { [string]$_.Name } | Where-Object { $_ } | Sort-Object -Unique } catch { }
}

function Get-DGBatteryCapacity {
    <# Design and full-charge capacity (mWh) from powercfg's battery report, or $null without a battery. Writes nothing lasting. #>
    [CmdletBinding()] param()
    if (-not @(Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue)) { return $null }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("dg-battery-$([guid]::NewGuid()).xml")
    try {
        $null = & powercfg.exe /batteryreport /xml /output $tmp 2>&1
        if (-not (Test-Path -LiteralPath $tmp)) { return $null }
        [xml]$x = Get-Content -LiteralPath $tmp -Raw
        $b = @($x.BatteryReport.Batteries.Battery)[0]
        if (-not $b) { return $null }
        [pscustomobject]@{ DesignMWh = [long]$b.DesignCapacity; FullChargeMWh = [long]$b.FullChargeCapacity }
    }
    catch { $null }
    finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
}

function Get-DGFirewallProfile {
    <# Windows Firewall profiles: name and whether each is on. #>
    [CmdletBinding()] param()
    try { Get-NetFirewallProfile -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ Name = [string]$_.Name; Enabled = [bool]$_.Enabled } } } catch { }
}

#endregion

#region Checks

function Test-DGHealthWithin([string]$Path, [string[]]$Roots) {
    foreach ($r in $Roots) { if ($r -and (Test-DGPathWithin -Path $Path -Root $r)) { return $true } }
    return $false
}

function Get-DGUpkeepCheck {
    <# Phase 2 checks (Areas Updates, Uptime, Disk, Security). Read-only, no administrator rights. #>
    [CmdletBinding()] param()
    $now = Get-Date
    $t = Get-DGHealthThreshold

    # Updates
    $u = Get-DGUpdateHistory
    if (-not $u -or -not $u.LastInstalled) { New-DGCheck 'Updates' 'Last update' INFO 'no update history readable' 'Settings > Windows Update' }
    else {
        $days = [int]($now - $u.LastInstalled).TotalDays
        $st = if ($days -gt $t.UpdateWarnDays) { 'WARN' } else { 'OK' }
        New-DGCheck 'Updates' 'Last update' $st "$days day(s) ago ($($u.LastInstalled.ToString('yyyy-MM-dd')), from $($u.Source))" $(if ($st -eq 'WARN') { 'Settings > Windows Update > Check for updates.' } else { '' })
    }
    if ($u -and $u.FailedLast30Days -gt 0) { New-DGCheck 'Updates' 'Failed updates' WARN "$($u.FailedLast30Days) failed in 30 days" 'Settings > Windows Update > Update history; retry, or run the Windows Update troubleshooter.' }
    $boot = Get-DGLastBoot
    $uptime = if ($boot) { [int]($now - $boot).TotalDays } else { $null }
    if (Get-DGPendingReboot) {
        $st = if ($null -ne $uptime -and $uptime -gt $t.RebootPendingWarnDays) { 'WARN' } else { 'INFO' }
        New-DGCheck 'Updates' 'Restart pending' $st "Windows is waiting for a restart$(if ($null -ne $uptime) { " (up $uptime day(s))" })" 'Restart to finish installing updates.'
    }
    else { New-DGCheck 'Updates' 'Restart pending' OK 'no restart pending' }

    # Windows version support (v0.16)
    $wv = Get-DGWindowsVersion
    if (-not $wv -or -not $wv.Version) { New-DGCheck 'Updates' 'Windows version' INFO 'not readable' }
    else {
        $name = "$($wv.Product) $($wv.Version) ($($wv.Edition))"
        $class = Get-DGWindowsEditionClass $wv.Edition
        $row = Get-DGWindowsLifecycle | Where-Object { $_.Product -eq $wv.Product -and $_.Version -eq $wv.Version } | Select-Object -First 1
        $end = if ($row -and $class) { $row.$class }
        if (-not $end) { New-DGCheck 'Updates' 'Windows version' WARN "$name is not in the lifecycle table" 'Look up its end of updates (learn.microsoft.com/lifecycle) and add it to devices.json windowsLifecycle.' }
        else {
            $days = [int][math]::Floor(($end - $now.Date).TotalDays)
            $about = if ($row.Estimated) { 'about ' } else { '' }
            if ($days -lt 0) { New-DGCheck 'Updates' 'Windows version' FAIL "$name stopped getting updates on $($end.ToString('yyyy-MM-dd'))" 'Settings > Windows Update: install the newest Windows version (a feature update), or replace the device if it cannot run it.' }
            elseif ($days -le $t.WindowsSupportWarnDays) { New-DGCheck 'Updates' 'Windows version' WARN "$name gets updates until $about$($end.ToString('yyyy-MM-dd')) ($days days)" 'Settings > Windows Update: install the newest Windows version before then.' }
            else { New-DGCheck 'Updates' 'Windows version' OK "$name gets updates until $about$($end.ToString('yyyy-MM-dd'))" }
        }
    }

    # Uptime
    if ($null -eq $uptime) { New-DGCheck 'Uptime' 'Since restart' INFO 'last boot time not readable' }
    elseif ($uptime -gt $t.UptimeInfoDays) { New-DGCheck 'Uptime' 'Since restart' INFO "$uptime days" 'A restart now and then clears memory leaks and finishes updates.' }
    else { New-DGCheck 'Uptime' 'Since restart' OK "$uptime day(s)" }

    # Disk
    $vols = @(Get-DGVolumeSpace)
    if (-not $vols) { New-DGCheck 'Disk' 'Free space' INFO 'volumes not readable' }
    foreach ($v in $vols) {
        $pct = [math]::Round(100 * $v.FreeGB / $v.SizeGB)
        $st = if ($pct -lt $t.FreeFailPercent) { 'FAIL' } elseif ($pct -lt $t.FreeWarnPercent) { 'WARN' } else { 'OK' }
        New-DGCheck 'Disk' "Free space ($($v.Drive))" $st "$pct% free ($($v.FreeGB) of $($v.SizeGB) GB)" $(if ($st -ne 'OK') { 'Settings > System > Storage > Cleanup recommendations; empty the Recycle Bin and Temp.' } else { '' })
    }
    $disks = @(Get-DGPhysicalDiskHealth)
    if ($disks) {
        $bad = @($disks | Where-Object { $_.Health -ne 'Healthy' })
        if ($bad) { New-DGCheck 'Disk' 'Disk health' FAIL "$(($bad | ForEach-Object { "$($_.Name): $($_.Health)" }) -join '; ')" 'Back up now, then check the disk with its maker''s tool; plan a replacement.' }
        else { New-DGCheck 'Disk' 'Disk health' OK "$($disks.Count) disk(s) healthy" }
    }
    else { New-DGCheck 'Disk' 'Disk health' INFO 'disk health not readable' }

    # Security
    $d = Get-DGDefenderStatus
    if (-not $d) { New-DGCheck 'Security' 'Antivirus' INFO 'Microsoft Defender not readable (another antivirus may be active)' 'Windows Security > Virus & threat protection' }
    elseif ($d.Mode -and $d.Mode -notin 'Normal', 'EDR Block Mode') { New-DGCheck 'Security' 'Antivirus' INFO "Microsoft Defender is in $($d.Mode) mode (another antivirus may be active)" }
    else {
        if (-not $d.RealTimeProtection) { New-DGCheck 'Security' 'Real-time protection' FAIL 'off' 'Windows Security > Virus & threat protection > Manage settings > Real-time protection.' }
        else { New-DGCheck 'Security' 'Real-time protection' OK 'on' }
        if ($d.SignatureAgeDays -gt $t.SignatureWarnDays) { New-DGCheck 'Security' 'Virus definitions' WARN "$($d.SignatureAgeDays) days old" 'Windows Security > Virus & threat protection > Protection updates.' }
        else { New-DGCheck 'Security' 'Virus definitions' OK "$($d.SignatureAgeDays) day(s) old" }
        if ($null -eq $d.FullScanAgeDays -or $d.FullScanAgeDays -gt $t.FullScanInfoDays) { New-DGCheck 'Security' 'Full scan' INFO $(if ($null -eq $d.FullScanAgeDays) { 'never run' } else { "$($d.FullScanAgeDays) days ago" }) 'Windows Security > Virus & threat protection > Scan options > Full scan.' }
        else { New-DGCheck 'Security' 'Full scan' OK "$($d.FullScanAgeDays) day(s) ago" }
    }
    $fw = @(Get-DGFirewallProfile)
    if (-not $fw) { New-DGCheck 'Security' 'Firewall' INFO 'firewall profiles not readable' }
    else {
        $off = @($fw | Where-Object { -not $_.Enabled })
        if ($off) { New-DGCheck 'Security' 'Firewall' FAIL "off for: $(($off | ForEach-Object { $_.Name }) -join ', ')" 'Windows Security > Firewall & network protection: turn each profile on.' }
        else { New-DGCheck 'Security' 'Firewall' OK "on for: $(($fw | ForEach-Object { $_.Name }) -join ', ')" }
    }

    # Smart App Control (v0.16): informational, never a warning; OK when it matches this device's expected state.
    $sac = Get-DGSmartAppControl
    $expect = (Get-DGHealthSetting).SmartAppControl
    if (-not $sac) { New-DGCheck 'Security' 'Smart App Control' INFO 'not readable (Windows 11 22H2 or later)' }
    elseif (-not $expect) { New-DGCheck 'Security' 'Smart App Control' INFO $sac.ToLowerInvariant() "Record what this device should have: dg-health-config -SmartAppControl $sac" }
    elseif ($sac -eq $expect) { New-DGCheck 'Security' 'Smart App Control' OK "$($sac.ToLowerInvariant()), as expected for this device" }
    else { New-DGCheck 'Security' 'Smart App Control' INFO "$($sac.ToLowerInvariant()); this device expects $($expect.ToLowerInvariant())" 'Windows Security > App & browser control > Smart App Control, or change the expectation: dg-health-config -SmartAppControl <state>' }
}

function Get-DGStabilityCheck {
    <# Phase 3 checks (Areas Stability, Space, Startup, Battery). Read-only, no administrator rights. #>
    [CmdletBinding()] param()
    $t = Get-DGHealthThreshold

    # Stability (30 days)
    $e = Get-DGStabilityEvent
    if (-not $e) { New-DGCheck 'Stability' 'Unexpected shutdowns' INFO 'event logs not readable' }
    else {
        $st = if ($e.UnexpectedShutdowns -gt $t.ShutdownWarnCount) { 'WARN' } else { 'OK' }
        New-DGCheck 'Stability' 'Unexpected shutdowns' $st "$($e.UnexpectedShutdowns) in 30 days" $(if ($st -eq 'WARN') { 'Look for a pattern: power, heat, drivers. Event Viewer > System, Kernel-Power 41.' } else { '' })
        $loops = @($e.CrashesByApp | Where-Object { $_.Count -gt $t.CrashLoopCount })
        if ($loops) { New-DGCheck 'Stability' 'App crashes' INFO "$($e.Crashes) in 30 days; repeated: $(($loops | ForEach-Object { "$($_.App) ($($_.Count))" }) -join ', ')" 'Update, repair or uninstall the repeating app.' }
        else { New-DGCheck 'Stability' 'App crashes' OK "$($e.Crashes) in 30 days, none repeating" }
    }

    # Space: Temp
    $tmp = Get-DGTempSize
    if (-not $tmp) { New-DGCheck 'Space' 'Temp folder' INFO 'not readable' }
    else {
        $gb = [math]::Round($tmp.SizeMB / 1024, 1)
        $st = if ($gb -gt $t.TempWarnGB) { 'WARN' } elseif ($gb -gt $t.TempInfoGB) { 'INFO' } else { 'OK' }
        New-DGCheck 'Space' 'Temp folder' $st "$(if ($tmp.Partial) { 'at least ' })$gb GB" $(if ($st -ne 'OK') { 'Settings > System > Storage > Temporary files, or Disk Cleanup.' } else { '' })
    }

    # Startup
    $items = @(Get-DGStartupItem)
    $st = if ($items.Count -gt $t.StartupInfoCount) { 'INFO' } else { 'OK' }
    New-DGCheck 'Startup' 'Startup programs' $st "$($items.Count)$(if ($items) { ": $($items -join ', ')" })" $(if ($st -eq 'INFO') { 'Task Manager > Startup apps: turn off what you do not need at sign-in.' } else { '' })
    # Programs on the devices.json drop list that still start at sign-in.
    $drops = @(); try { $drops = @(Get-DGDeviceDrop | Where-Object { $_.Match.Count }) } catch { }
    if ($drops) {
        $hits = @(foreach ($d in $drops) {
                $m = @($items | Where-Object { $n = $_; @($d.Match | Where-Object { $n -like $_ }).Count })
                if ($m) { "$($d.Name) ($($m -join ', '))" }
            })
        if ($hits) { New-DGCheck 'Startup' 'Dropped but starting' WARN ($hits -join '; ') 'Turn them off in Task Manager > Startup apps, or uninstall them (Settings > Apps). DeviceGuider never removes anything itself.' }
        else { New-DGCheck 'Startup' 'Dropped but starting' OK "none of $($drops.Count) dropped program(s) start at sign-in" }
    }

    # Battery (laptops only)
    $b = Get-DGBatteryCapacity
    if ($b -and $b.DesignMWh -gt 0) {
        $pct = [math]::Round(100 * $b.FullChargeMWh / $b.DesignMWh)
        $st = if ($pct -lt $t.BatteryWarnPercent) { 'WARN' } elseif ($pct -lt $t.BatteryInfoPercent) { 'INFO' } else { 'OK' }
        New-DGCheck 'Battery' 'Battery capacity' $st "$pct% of design ($($b.FullChargeMWh) of $($b.DesignMWh) mWh)" $(if ($st -ne 'OK') { 'Plan a battery replacement; avoid long periods at 100% charge.' } else { '' })
    }
}

function Get-DGHealthCheck {
    <# All checks as check objects (Areas Preservation, Encryption, Updates, Uptime, Disk, Security, Stability, Space, Startup, Battery, Verdict). Read-only. #>
    [CmdletBinding()] param()
    $s = Get-DGHealthSetting
    $checks = [System.Collections.Generic.List[object]]::new()

    # Repositories
    if (-not $s.RepoWorkspaces.Count) {
        $checks.Add((New-DGCheck 'Preservation' 'Repositories' INFO 'no workspaces chosen for this check' 'dg-health-config -RepoWorkspaces <workspace>'))
    }
    else {
        foreach ($id in $s.RepoWorkspaces) {
            $ws = $null; try { $ws = Get-DGWorkspace -Id $id } catch { }
            if (-not $ws) { $checks.Add((New-DGCheck 'Preservation' "Repositories ($id)" WARN 'workspace no longer in the registry' 'dg-health-config -RepoWorkspaces <workspace>')); continue }
            $repos = @(Get-DGHealthRepository -Path $ws.Path)
            $bad = @($repos | Where-Object { $_.Changed -gt 0 -or $_.Unpushed -ne 0 })
            if (-not $repos) { $checks.Add((New-DGCheck 'Preservation' "Repositories ($id)" INFO 'no repositories found')) }
            elseif ($bad) {
                $what = ($bad | ForEach-Object {
                        $parts = @(if ($_.Changed) { "$($_.Changed) uncommitted" }; if ($_.Unpushed -gt 0) { "$($_.Unpushed) unpushed" }; if ($_.Unpushed -lt 0) { 'no upstream' })
                        "$($_.Name) ($($parts -join ', '))"
                    }) -join '; '
                $checks.Add((New-DGCheck 'Preservation' "Repositories ($id)" WARN "$($bad.Count) of $($repos.Count) not safe: $what" 'Commit and push them (or give them an upstream).'))
            }
            else { $checks.Add((New-DGCheck 'Preservation' "Repositories ($id)" OK "$($repos.Count) repositories, all pushed")) }
        }
    }

    # Known folders
    $roots = @(Get-DGOneDriveRoot)
    $kf = Get-DGKnownFolder
    $outside = @($kf.Keys | Where-Object { -not (Test-DGHealthWithin $kf[$_] $roots) })
    if (-not $roots) { $checks.Add((New-DGCheck 'Preservation' 'Known folders' WARN 'OneDrive is not signed in: Desktop, Documents and Pictures are not backed up' 'Sign in to OneDrive, then Settings > Accounts > Windows backup > OneDrive folder syncing.')) }
    elseif ($outside) { $checks.Add((New-DGCheck 'Preservation' 'Known folders' WARN "not in OneDrive: $($outside -join ', ')" 'Settings > Accounts > Windows backup > OneDrive folder syncing.')) }
    else { $checks.Add((New-DGCheck 'Preservation' 'Known folders' OK 'Desktop, Documents and Pictures are in OneDrive')) }

    # Loose data: recent, sizeable folders outside OneDrive, the workspaces and the ignore list.
    $skip = @($roots) + @($s.LooseIgnore)
    $wsRoot = $null; try { $wsRoot = (Get-DGDevice).workspaceRoot } catch { }
    if ($wsRoot) { $skip += $wsRoot }
    $since = (Get-Date).AddDays(-$s.LooseDays)
    $loose = foreach ($p in Get-DGLooseFolderCandidate) {
        if (Test-DGHealthWithin $p $skip) { continue }
        # A folder that contains the workspace root (C:\Source for C:\Source\Repos) is skipped too.
        if ($wsRoot -and (Test-DGPathWithin -Path $wsRoot -Root $p)) { continue }
        $z = Get-DGFolderSize -Path $p
        if ($z.SizeMB -ge $s.LooseMinimumMB -and $z.Newest -and $z.Newest -ge $since) { $z }
    }
    $loose = @($loose)
    if ($loose) {
        $what = ($loose | ForEach-Object { "$($_.Path) ($(if ($_.Partial) { 'at least ' })$($_.SizeMB) MB, changed $($_.Newest.ToString('yyyy-MM-dd')))" }) -join '; '
        $checks.Add((New-DGCheck 'Preservation' 'Loose data' WARN "$($loose.Count) folder(s) outside any backup: $what" 'Move into OneDrive or a workspace, or: dg-health-config -IgnoreLoose <folder>'))
    }
    else { $checks.Add((New-DGCheck 'Preservation' 'Loose data' OK "nothing over $($s.LooseMinimumMB) MB changed in $($s.LooseDays) days outside OneDrive and the workspaces")) }

    # Encryption and confirmations
    $bl = Get-DGBitLockerProtection
    $blStatus = switch ($bl) { 'On' { 'OK' } 'Encrypting' { 'INFO' } 'Unknown' { 'INFO' } default { 'WARN' } }
    $blRemedy = switch ($bl) { 'Off' { 'Turn on device encryption: Settings > Privacy & security > Device encryption.' } 'Suspended' { 'Resume protection: Manage BitLocker > Resume protection.' } default { '' } }
    $checks.Add((New-DGCheck 'Encryption' "Drive encryption ($env:SystemDrive)" $blStatus $bl.ToLowerInvariant() $blRemedy))
    $confirmed = Get-DGHealthConfirmation
    foreach ($k in $script:DGHealthConfirmations.Keys) {
        $c = $script:DGHealthConfirmations[$k]
        $area = if ($k -eq 'RecoveryKey') { 'Encryption' } else { 'Preservation' }
        if ($k -eq 'RecoveryKey' -and $bl -eq 'Off') { $checks.Add((New-DGCheck $area $c.Name INFO 'not needed while the drive is not encrypted')); continue }
        if (-not $confirmed.ContainsKey($k)) { $checks.Add((New-DGCheck $area $c.Name WARN 'never confirmed' $c.Remedy)); continue }
        $age = [int]((Get-Date) - $confirmed[$k]).TotalDays
        if ($c.ContainsKey('WarnDays')) {
            $limit = (Get-DGHealthThreshold)[$c.WarnDays]; $age = ((Get-Date).Date - $confirmed[$k].Date).Days
            if ($age -gt $limit) { $checks.Add((New-DGCheck $area $c.Name WARN "confirmed $($confirmed[$k].ToString('yyyy-MM-dd')), $age days ago (over $limit)" $c.Remedy)) }
            else { $checks.Add((New-DGCheck $area $c.Name OK "confirmed $($confirmed[$k].ToString('yyyy-MM-dd')), $age day(s) ago")) }
        }
        elseif ($age -gt $script:DGHealthMaxAgeDays) { $checks.Add((New-DGCheck $area $c.Name WARN "confirmed $($confirmed[$k].ToString('yyyy-MM-dd')), over a year ago" $c.Remedy)) }
        else { $checks.Add((New-DGCheck $area $c.Name OK "confirmed $($confirmed[$k].ToString('yyyy-MM-dd'))")) }
    }

    # Phase 2: updates, uptime, disk, security. These report the device's upkeep; they do not block a reformat.
    foreach ($c in (Get-DGUpkeepCheck)) { $checks.Add($c) }
    # Phase 3: stability, space, startup, battery. Also upkeep: never blocks the verdict.
    foreach ($c in (Get-DGStabilityCheck)) { $checks.Add($c) }

    # Group by area for the report (stable: checks keep their order within an area).
    $order = @{ Preservation = 0; Encryption = 1; Updates = 2; Uptime = 3; Disk = 4; Security = 5; Stability = 6; Space = 7; Startup = 8; Battery = 9 }
    $checks = [System.Collections.Generic.List[object]]@($checks | Sort-Object -Stable { $order[$_.Area] })

    # Verdict: only what a reformat could lose (preservation and recovery), not upkeep.
    $nonBlocking = @($script:DGHealthConfirmations.Values | Where-Object { $_.ContainsKey('Verdict') -and -not $_.Verdict } | ForEach-Object { $_.Name })
    $blocking = @($checks | Where-Object { $_.Status -in 'WARN', 'FAIL' -and $_.Area -in 'Preservation', 'Encryption' -and $_.Check -notlike 'Drive encryption*' -and $_.Check -notin $nonBlocking })
    if ($blocking) { $checks.Add((New-DGCheck 'Verdict' 'Ready to reformat' WARN "no: $(($blocking | ForEach-Object { $_.Check }) -join ', ')" 'Fix the warnings above first.')) }
    else { $checks.Add((New-DGCheck 'Verdict' 'Ready to reformat' OK 'yes: nothing found that a reformat would lose')) }
    return $checks
}

#endregion

#region Commands

function Save-DGHealthSnapshot {
    <# Saves check results (no file contents) to state\health\snapshots; keeps the newest 26. #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Mandatory)][object[]]$Checks)
    $dir = Get-DGStatePath -Name 'health\snapshots'
    $path = Join-Path $dir "$((Get-Date).ToString('yyyy-MM-dd-HHmmss')).json"
    if (-not $PSCmdlet.ShouldProcess($path, 'Save health snapshot')) { return }
    $snapshot = [ordered]@{ schemaVersion = 1; taken = (Get-Date).ToString('o'); checks = @($Checks | ForEach-Object { [ordered]@{ area = $_.Area; check = $_.Check; status = $_.Status; detail = $_.Detail } }) }
    Write-DGJson -Path $path -InputObject $snapshot
    Get-ChildItem -LiteralPath $dir -Filter '*.json' | Sort-Object Name -Descending | Select-Object -Skip $script:DGHealthSnapshotsKept | Remove-Item -Force
    return $path
}

function Get-DGHealthSnapshot {
    <# The newest saved snapshot, or $null. #>
    [CmdletBinding()] param()
    $dir = Get-DGStatePath -Name 'health\snapshots'
    $f = Get-ChildItem -LiteralPath $dir -Filter '*.json' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $f) { return $null }
    $j = Read-DGJson -Path $f.FullName -Description 'Health snapshot'
    [pscustomobject]@{ Taken = [datetime]$j.taken; Checks = @($j.checks); Path = $f.FullName }
}

function Confirm-DGHealthItem {
    <# Records today's date for something confirmed by hand. Never asks for or stores the secret. #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Mandatory)][string]$Name)
    if (-not $script:DGHealthConfirmations.Contains($Name)) { throw "Unknown confirmation '$Name'. Known: $($script:DGHealthConfirmations.Keys -join ', ')." }
    $path = Get-DGStatePath -Name 'health\confirmations.json'
    $all = [ordered]@{}
    foreach ($e in (Get-DGHealthConfirmation).GetEnumerator()) { $all[$e.Key] = $e.Value.ToString('yyyy-MM-dd') }
    $all[$Name] = (Get-Date).ToString('yyyy-MM-dd')
    if ($PSCmdlet.ShouldProcess($path, "Record confirmation: $Name")) { Write-DGJson -Path $path -InputObject $all }
}

#region Elevated readings (one administrator prompt)

# Runs in an elevated pwsh; writes JSON to the path in $args[0]. Readings only: types, states and
# counts, never keys, recovery passwords or serial numbers.
$script:DGElevatedScript = @'
$out = $args[0]
$r = [ordered]@{ taken = (Get-Date).ToString('o') }
try {
    $b = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
    $r.bitlocker = [ordered]@{ volumeStatus = [string]$b.VolumeStatus; protectionStatus = [string]$b.ProtectionStatus; protectors = @($b.KeyProtector | ForEach-Object { [string]$_.KeyProtectorType } | Sort-Object -Unique) }
} catch { $r.bitlocker = $null }
try { $t = Get-Tpm -ErrorAction Stop; $r.tpm = [ordered]@{ present = [bool]$t.TpmPresent; ready = [bool]$t.TpmReady } } catch { $r.tpm = $null }
try { $r.secureBoot = [bool](Confirm-SecureBootUEFI -ErrorAction Stop) } catch { $r.secureBoot = $null }
try {
    $r.disks = @(Get-PhysicalDisk -ErrorAction Stop | ForEach-Object {
        $c = $_ | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
        [ordered]@{ name = [string]$_.FriendlyName; wear = $(if ($c) { $c.Wear }); temperature = $(if ($c) { $c.Temperature }); readErrors = $(if ($c) { $c.ReadErrorsUncorrected }) }
    })
} catch { $r.disks = @() }
try {
    $w = (vssadmin list writers) -join "`n"
    $blocks = @($w -split '(?m)^Writer name:' | Select-Object -Skip 1)
    $r.vss = [ordered]@{ writers = $blocks.Count; failing = @($blocks | Where-Object { $_ -notmatch 'State: \[1\] Stable' -or $_ -notmatch 'Last error: No error' } | ForEach-Object { ($_ -split "`n")[0].Trim().Trim("'") }) }
} catch { $r.vss = $null }
try {
    $rp = @(Get-ComputerRestorePoint -ErrorAction Stop)
    $r.restorePoints = [ordered]@{ count = $rp.Count; newest = $(if ($rp) { ([Management.ManagementDateTimeConverter]::ToDateTime(($rp | Sort-Object CreationTime -Descending | Select-Object -First 1).CreationTime)).ToString('o') }) }
} catch { $r.restorePoints = $null }
$r | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $out -Encoding utf8
'@

function Invoke-DGHealthElevatedReading {
    <# Runs the elevated readings in one elevated PowerShell (one Windows prompt). Returns them, or $null if declined or failed. #>
    [CmdletBinding()] param()
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("dg-elevated-$([guid]::NewGuid()).json")
    $script = "& { $script:DGElevatedScript } '$tmp'"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    $pwsh = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
    try {
        $null = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded) -Verb RunAs -Wait -PassThru -WindowStyle Hidden
        if (-not (Test-Path -LiteralPath $tmp)) { return $null }
        return (Get-Content -LiteralPath $tmp -Raw | ConvertFrom-Json)
    }
    catch { return $null }
    finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
}

function Get-DGElevatedCheck {
    <# Checks from the elevated readings (BitLocker detail, TPM, Secure Boot, SSD wear, VSS writers, restore points). #>
    [CmdletBinding()] param([AllowNull()]$Reading)
    if (-not $Reading) { New-DGCheck 'Elevated' 'Elevated readings' INFO 'skipped: the administrator prompt was declined or failed' 'dg-health -Elevated, and accept the Windows prompt.'; return }
    $p = { param($o, $n) if ($o -and $null -ne $o.PSObject.Properties[$n]) { $o.$n } }
    $t = Get-DGHealthThreshold

    $b = & $p $Reading 'bitlocker'
    if ($b) {
        $prot = @(& $p $b 'protectors')
        $hasRecovery = $prot -contains 'RecoveryPassword'
        $st = if ((& $p $b 'protectionStatus') -eq 'On' -and $hasRecovery) { 'OK' } elseif ((& $p $b 'protectionStatus') -eq 'On') { 'WARN' } else { 'INFO' }
        New-DGCheck 'Encryption' 'BitLocker detail' $st "$(& $p $b 'volumeStatus'), protection $((& $p $b 'protectionStatus')); protectors: $(if ($prot) { $prot -join ', ' } else { 'none' })" $(if ($st -eq 'WARN') { 'No recovery password protector: add one (manage-bde -protectors -add C: -RecoveryPassword) and save it.' } else { '' })
    }
    else { New-DGCheck 'Encryption' 'BitLocker detail' INFO 'not readable' }

    $tpm = & $p $Reading 'tpm'
    if ($tpm) { New-DGCheck 'Security' 'TPM' $(if ((& $p $tpm 'present') -and (& $p $tpm 'ready')) { 'OK' } else { 'WARN' }) "present: $(& $p $tpm 'present'), ready: $(& $p $tpm 'ready')" }
    $sb = & $p $Reading 'secureBoot'
    New-DGCheck 'Security' 'Secure Boot' $(if ($sb -eq $true) { 'OK' } elseif ($sb -eq $false) { 'WARN' } else { 'INFO' }) $(if ($null -eq $sb) { 'not readable (legacy BIOS or not supported)' } elseif ($sb) { 'on' } else { 'off' }) $(if ($sb -eq $false) { 'Turn on Secure Boot in the UEFI firmware settings.' } else { '' })

    foreach ($d in @(& $p $Reading 'disks')) {
        $wear = & $p $d 'wear'; $temp = & $p $d 'temperature'; $err = & $p $d 'readErrors'
        $st = 'OK'; $notes = @()
        if ($null -ne $wear) { $notes += "wear $wear%"; if ($wear -ge $t.SsdWearFailPercent) { $st = 'FAIL' } elseif ($wear -ge $t.SsdWearWarnPercent) { $st = 'WARN' } }
        if ($null -ne $temp -and $temp -gt 0) { $notes += "$temp °C"; if ($temp -ge $t.DiskTempWarnC -and $st -eq 'OK') { $st = 'WARN' } }
        if ($err) { $notes += "$err uncorrected read errors"; $st = 'FAIL' }
        if (-not $notes) { $notes = @('no reliability counters') ; $st = 'INFO' }
        New-DGCheck 'Disk' "Disk reliability ($(& $p $d 'name'))" $st ($notes -join ', ') $(if ($st -in 'WARN', 'FAIL') { 'Back up now and plan a replacement; check the maker''s tool.' } else { '' })
    }

    $v = & $p $Reading 'vss'
    if ($v) {
        $failing = @(& $p $v 'failing')
        if ($failing) { New-DGCheck 'Preservation' 'Shadow copy writers' WARN "$($failing.Count) of $(& $p $v 'writers') not stable: $($failing -join ', ')" 'Restart, then check again; persistent failures break backups and restore points.' }
        else { New-DGCheck 'Preservation' 'Shadow copy writers' OK "$(& $p $v 'writers') writers stable" }
    }
    $rp = & $p $Reading 'restorePoints'
    if ($rp) {
        $n = [int](& $p $rp 'count')
        if ($n -eq 0) { New-DGCheck 'Preservation' 'Restore points' INFO 'none' 'Optional: System Protection > Configure > Turn on system protection for C:.' }
        else { New-DGCheck 'Preservation' 'Restore points' OK "$n; newest $(([datetime](& $p $rp 'newest')).ToString('yyyy-MM-dd'))" }
    }
}

#endregion

function Invoke-DGHealth {
    <#
        dg-health: device health (preservation, encryption, updates, uptime, disk, security, stability,
        space, startup, battery), read-only. -Record saves a snapshot; -Confirmed
        RecoveryKey|AccountRecovery|OfflineBackup records a confirmation; -Elevated adds readings that need administrator rights (one Windows prompt:
        BitLocker detail, TPM, Secure Boot, SSD wear, shadow copy writers, restore points); -PassThru
        returns the checks.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([switch]$Record, [ValidateSet('RecoveryKey', 'AccountRecovery', 'OfflineBackup')][string]$Confirmed, [switch]$Elevated, [switch]$PassThru)
    if ($Confirmed) {
        Confirm-DGHealthItem -Name $Confirmed
        if (-not $WhatIfPreference -and -not $env:DG_QUIET) { Write-Host "Recorded: $($script:DGHealthConfirmations[$Confirmed].Name), $((Get-Date).ToString('yyyy-MM-dd'))." -ForegroundColor Green }
        return
    }
    if (-not $env:DG_QUIET) { Write-Host 'Checking (sizing folders can take a minute)...' -ForegroundColor Gray }
    $checks = @(Get-DGHealthCheck)
    if ($Elevated) {
        if (-not $env:DG_QUIET) { Write-Host 'Elevated readings: accept the Windows prompt...' -ForegroundColor Gray }
        $extra = @(Get-DGElevatedCheck -Reading (Invoke-DGHealthElevatedReading))
        # Keep the verdict last.
        $verdict = @($checks | Where-Object Area -eq 'Verdict')
        $checks = @($checks | Where-Object Area -ne 'Verdict') + $extra + $verdict
    }
    if ($Record) { $null = Save-DGHealthSnapshot -Checks $checks }
    if ($PassThru) { return $checks }
    Write-DGCheckReport -Checks $checks -Title "DeviceGuider health - $env:COMPUTERNAME"
}

function Test-DGHealthState {
    <# A dg-map row from the newest snapshot (no scanning): '(device)', 'Device health'. #>
    [CmdletBinding()] param()
    $snap = Get-DGHealthSnapshot
    $row = { param($state, $summary, $detail, $remedy) [pscustomobject]@{ PSTypeName = 'DeviceGuider.ContextResult'; Workspace = '(device)'; Service = 'Device health'; State = $state; Summary = $summary; Detail = $detail; Remedy = $remedy } }
    if (-not $snap) { return (& $row 'Info' 'not checked yet' 'no health snapshot' 'dg-health -Record') }
    $age = [int]((Get-Date) - $snap.Taken).TotalDays
    $warn = @($snap.Checks | Where-Object { $_.status -in 'WARN', 'FAIL' -and $_.area -ne 'Verdict' })
    $when = "checked $($snap.Taken.ToString('yyyy-MM-dd'))"
    if ($warn) { & $row 'Warn' "$($warn.Count) issue(s)" "$when; $(($warn | ForEach-Object check) -join ', ')" 'dg-health' }
    elseif ($age -gt 30) { & $row 'Warn' 'check is old' "$when ($age days ago)" 'dg-health -Record' }
    else { & $row 'OK' 'no issues' $when '' }
}

Set-Alias -Name dg-health -Value Invoke-DGHealth
Set-Alias -Name dg-health-config -Value Set-DGHealthSetting

#endregion

Register-DGProvider -Name 'Health' -Order 50 -Status {
    $snap = Get-DGHealthSnapshot
    [ordered]@{ HealthChecked = $(if ($snap) { $snap.Taken.ToString('yyyy-MM-dd') } else { 'never (dg-health -Record)' }) }
} -Doctor {
    param([switch]$SkipIdentity)
    # Cheap checks only: dg-health itself sizes folders and asks git.
    try { $s = Get-DGHealthSetting } catch { New-DGCheck 'Health' 'Settings' FAIL $_.Exception.Message 'Fix device.json health, or re-run dg-health-config.'; return }
    New-DGCheck 'Health' 'Settings' INFO "repositories checked in: $(if ($s.RepoWorkspaces.Count) { $s.RepoWorkspaces -join ', ' } else { 'none chosen' })"
    $row = Test-DGHealthState
    $status = @{ OK = 'OK'; Warn = 'WARN'; Info = 'INFO' }[$row.State]
    New-DGCheck 'Health' 'Last check' $status "$($row.Summary) - $($row.Detail)" $row.Remedy
}

Export-ModuleMember -Function * -Alias dg-health, dg-health-config
