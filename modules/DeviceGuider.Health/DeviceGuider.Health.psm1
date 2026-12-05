#Requires -Version 7.2
<#
    DeviceGuider.Health
    Device health, phase 1: would anything be lost if this device were reformatted today, and can its
    encryption be undone safely?

    - dg-health                  runs the checks (read-only; can take a minute: it sizes folders)
    - dg-health -Record          also saves a snapshot (check results only) for dg-map and dg-doctor
    - dg-health -Confirmed <name> records that I confirmed something by hand (RecoveryKey, AccountRecovery);
                                 a date, never the secret itself
    - dg-health-config           this device's choices, kept in device.json 'health':
                                 which workspaces' repositories to check, and loose-data settings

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
}
$script:DGHealthMaxAgeDays = 365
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
    }
    if ($h) {
        foreach ($k in @($h.PSObject.Properties | ForEach-Object { $_.Name })) {
            if ($k -notin 'repoWorkspaces', 'looseIgnore', 'looseMinimumMB', 'looseDays') { throw "Device profile 'health': unknown field '$k'." }
        }
    }
    if ($s.LooseMinimumMB -lt 1 -or $s.LooseDays -lt 1) { throw "Device profile 'health': looseMinimumMB and looseDays must be positive." }
    return $s
}

function Set-DGHealthSetting {
    <#
        dg-health-config: this device's health choices, in device.json.
        -RepoWorkspaces rkp       check repositories in these workspaces (replaces the list; @() for none)
        -IgnoreLoose C:\Media     never report these folders as loose data (added to the list)
        -LooseMinimumMB / -LooseDays   what counts as loose data (default: over 100 MB, changed in 90 days)
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([AllowEmptyCollection()][string[]]$RepoWorkspaces, [string[]]$IgnoreLoose, [int]$LooseMinimumMB, [int]$LooseDays)
    $path = Get-DGDevicePath
    $device = Read-DGJson -Path $path -Description 'Device profile'
    $current = Get-DGHealthSetting
    $h = [ordered]@{ repoWorkspaces = $current.RepoWorkspaces; looseIgnore = $current.LooseIgnore; looseMinimumMB = $current.LooseMinimumMB; looseDays = $current.LooseDays }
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

#endregion

#region Checks

function Test-DGHealthWithin([string]$Path, [string[]]$Roots) {
    foreach ($r in $Roots) { if ($r -and (Test-DGPathWithin -Path $Path -Root $r)) { return $true } }
    return $false
}

function Get-DGHealthCheck {
    <# All phase 1 checks as check objects (Area Preservation, Encryption, Verdict). Read-only. #>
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
        if ($age -gt $script:DGHealthMaxAgeDays) { $checks.Add((New-DGCheck $area $c.Name WARN "confirmed $($confirmed[$k].ToString('yyyy-MM-dd')), over a year ago" $c.Remedy)) }
        else { $checks.Add((New-DGCheck $area $c.Name OK "confirmed $($confirmed[$k].ToString('yyyy-MM-dd'))")) }
    }

    # Group by area for the report (stable: checks keep their order within an area).
    $order = @{ Preservation = 0; Encryption = 1 }
    $checks = [System.Collections.Generic.List[object]]@($checks | Sort-Object -Stable { $order[$_.Area] })

    # Verdict
    $blocking = @($checks | Where-Object { $_.Status -in 'WARN', 'FAIL' -and $_.Check -notlike 'Drive encryption*' })
    if ($blocking) { $checks.Add((New-DGCheck 'Verdict' 'Ready to reformat' WARN "no: $(($blocking | ForEach-Object Check) -join ', ')" 'Fix the warnings above first.')) }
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

function Invoke-DGHealth {
    <#
        dg-health: phase 1 device health (preservation and encryption), read-only.
        -Record saves a snapshot; -Confirmed RecoveryKey|AccountRecovery records a confirmation;
        -PassThru returns the checks.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([switch]$Record, [ValidateSet('RecoveryKey', 'AccountRecovery')][string]$Confirmed, [switch]$PassThru)
    if ($Confirmed) {
        Confirm-DGHealthItem -Name $Confirmed
        if (-not $WhatIfPreference -and -not $env:DG_QUIET) { Write-Host "Recorded: $($script:DGHealthConfirmations[$Confirmed].Name), $((Get-Date).ToString('yyyy-MM-dd'))." -ForegroundColor Green }
        return
    }
    if (-not $env:DG_QUIET) { Write-Host 'Checking (sizing folders can take a minute)...' -ForegroundColor Gray }
    $checks = @(Get-DGHealthCheck)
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
