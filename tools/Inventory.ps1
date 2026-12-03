#Requires -Version 5.1
<#
.SYNOPSIS
    Standalone, read-only device discovery and inventory. Writes a timestamped bundle of JSON
    files plus a human-readable summary describing this device.

.DESCRIPTION
    Built to run on an unhealthy or unprovisioned Windows device:
      * self-contained: does not load the DeviceGuider runtime, profile or modules;
      * runs in Windows PowerShell 5.1 (present on every Windows) and PowerShell 7;
      * read-only: writes only inside its own bundle folder;
      * offline: makes no network calls unless -Winget is given;
      * fault-tolerant: every probe is isolated; a failure is recorded, never fatal.

    Sections (all by default):
      system        OS, edition, build, firmware, Secure Boot, TPM*, CPU, memory, locale
      hardware      GPUs, physical disks, network adapters, batteries, devices with problems
      drivers       signed PnP drivers (provider, version, date, INF)
      windows       updates, optional features, capabilities*, services, scheduled tasks,
                    startup items, machine/user environment (secret-like values redacted),
                    PATH, security products, firewall, power plan, WSL, key settings
      applications  installed programs (registry), Store/MSIX packages, winget export (-Winget)
      devtools      common SDKs and tools on PATH with versions, .NET SDKs/runtimes, global
                    npm packages, .NET tools, Python installs, PowerShell modules
      storage       volumes, partitions, BitLocker state, shares, network drives, top-level
                    folders of fixed volumes, user profiles on this device
      userprofile   known folders (and redirection), profile top level, AppData top level
      sync          sync clients (OneDrive, Dropbox, Google Drive, iCloud, ...) and their folders
      credentials   PRESENCE ONLY: Credential Manager targets, SSH/GPG/cloud CLI credential
                    files, password manager data folders, certificates with private keys.
                    Secret contents are never read.
    * needs an elevated session; otherwise recorded as 'requires elevation'.

    The bundle identifies this device and its user (serial numbers, user and folder names,
    credential target names). Treat it as private: keep it out of public repositories.

.PARAMETER OutputPath
    Folder that receives the bundle. Default: %LOCALAPPDATA%\DeviceGuider\inventory. On a
    device you are about to rebuild, point it at external media.
.PARAMETER Section
    Sections to collect (default: all).
.PARAMETER Winget
    Also run 'winget export' (package ids for reinstallation). May contact winget sources and
    accepts their source agreements; off by default.
.PARAMETER MeasureFolders
    Also measure sizes and file counts of data locations (non-standard top-level folders of
    fixed volumes, user profile folders). Can take minutes; never follows links. Files that
    are only in the cloud (sync placeholders) are counted separately.
.PARAMETER ExtraTools
    Additional command names to look for on PATH (probed with --version).
.PARAMETER Zip
    Also write <bundle>.zip next to the bundle folder.
.EXAMPLE
    .\tools\Inventory.ps1
    .\tools\Inventory.ps1 -OutputPath E:\ -MeasureFolders -Zip
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\Inventory.ps1 -Section system,storage
#>
[CmdletBinding()]
param(
    [string]$OutputPath,
    # Section names; a comma-separated string also works (needed with powershell.exe -File).
    [string[]]$Section,
    [switch]$Winget,
    [switch]$MeasureFolders,
    [string[]]$ExtraTools = @(),
    [switch]$Zip,
    [ValidateRange(1, 3600)][int]$CommandTimeoutSeconds = 30,
    [ValidateRange(1, 86400)][int]$MeasureTimeoutSeconds = 300,
    # Profile folder to inspect for userprofile/sync/credentials. For testing; default: current user.
    [string]$ProfileRoot = $env:USERPROFILE
)
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$InventorySchemaVersion = 1
$InventoryToolVersion = '0.2.0'
$InventorySections = @('system', 'hardware', 'drivers', 'windows', 'applications', 'devtools', 'storage', 'userprofile', 'sync', 'credentials')

# ------------------------------------------------------------------------------------------
# Primitives
# ------------------------------------------------------------------------------------------

function ConvertTo-InvData {
    <# Normalizes any value into JSON-safe data: ISO dates, enum names, ordered dictionaries. #>
    param($Value, [int]$Depth = 0)
    if ($null -eq $Value) { return $null }
    if ($Depth -gt 12) { return [string]$Value }
    if ($Value -is [string]) { return [string]$Value }
    if ($Value -is [char]) { return [string]$Value }
    if ($Value -is [bool]) { return $Value }
    if ($Value -is [datetime]) { return $Value.ToString('o') }
    if ($Value -is [datetimeoffset]) { return $Value.ToString('o') }
    if ($Value -is [enum]) { return $Value.ToString() }
    if ($Value -is [byte] -or $Value -is [sbyte] -or $Value -is [int16] -or $Value -is [uint16] -or $Value -is [int] -or $Value -is [uint32] -or
        $Value -is [long] -or $Value -is [uint64] -or $Value -is [single] -or $Value -is [double] -or $Value -is [decimal]) { return $Value }
    if ($Value -is [System.ValueType]) { return $Value.ToString() }
    if ($Value -is [System.Collections.IDictionary]) {
        $o = [ordered]@{}
        foreach ($k in $Value.Keys) { $o[[string]$k] = ConvertTo-InvData $Value[$k] ($Depth + 1) }
        return $o
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $list = New-Object System.Collections.ArrayList
        foreach ($i in $Value) { [void]$list.Add((ConvertTo-InvData $i ($Depth + 1))) }
        return , $list.ToArray()
    }
    $o = [ordered]@{}
    foreach ($p in $Value.PSObject.Properties) {
        if ($p.MemberType -notin 'NoteProperty', 'Property', 'AliasProperty') { continue }
        try { $v = $p.Value } catch { continue }
        $o[$p.Name] = ConvertTo-InvData $v ($Depth + 1)
    }
    return $o
}

function Write-InvJson {
    <# Writes UTF-8 JSON without BOM (identical in Windows PowerShell 5.1 and PowerShell 7). #>
    param([Parameter(Mandatory)][string]$Path, $InputObject)
    $json = ConvertTo-Json -InputObject (ConvertTo-InvData $InputObject) -Depth 20
    [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Write-InvText {
    param([Parameter(Mandatory)][string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-InvFileHash {
    param([Parameter(Mandatory)][string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($Path)
    try { return (($sha.ComputeHash($fs) | ForEach-Object { $_.ToString('x2') }) -join '') } finally { $fs.Dispose(); $sha.Dispose() }
}

function Test-InvElevated {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-InvRegValue {
    <# A registry value, or $null when the key or value is absent. #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name)
    try { return (Get-Item -LiteralPath $Path -ErrorAction Stop).GetValue($Name) } catch { return $null }
}

$InvEmailPattern = '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'
$InvSecretNamePattern = '(?i)(token|secret|passw|pwd|apikey|api_key|access_?key|private_?key|credential|auth|cookie|session|connectionstring|conn_?str)'
$InvSecretValuePattern = '^(sk-|ghp_|gho_|ghu_|ghs_|github_pat_|glpat-|xox[abposr]-|AKIA|ASIA|AIza|eyJ)'

function Protect-InvText {
    <# Removes e-mail addresses and user= values from free text (command lines, target names). #>
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $t = $Text -replace $InvEmailPattern, '<email>'
    return ($t -replace '(?i)\b(user(name)?=)[^;,\s]+', '$1<redacted>')
}

function Protect-InvEnvValue {
    <# Environment value as recorded: redacted when the name or the value looks like a secret. #>
    param([Parameter(Mandatory)][string]$Name, [AllowNull()][string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return $Value }
    if ($Name -match $InvSecretNamePattern -or $Value -match $InvSecretValuePattern) { return '<redacted>' }
    return (Protect-InvText $Value)
}

function Invoke-InvCommand {
    <#
        Runs an executable with a hard timeout (the process tree is killed on expiry), stdin
        closed, and output captured. Never throws: failures are reported in the result.
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutSeconds = 30,
        [hashtable]$Environment = @{}
    )
    $r = [ordered]@{ exitCode = $null; stdout = ''; stderr = ''; timedOut = $false; error = $null }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (@($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    # Keep probes quiet, non-interactive and offline where tools allow it.
    $quiet = @{
        NO_COLOR = '1'; NO_UPDATE_NOTIFIER = '1'; GIT_TERMINAL_PROMPT = '0'; GCM_INTERACTIVE = 'never'
        DOTNET_NOLOGO = '1'; DOTNET_CLI_TELEMETRY_OPTOUT = '1'; DOTNET_SKIP_FIRST_TIME_EXPERIENCE = '1'
        COREPACK_ENABLE_NETWORK = '0'; COREPACK_ENABLE_DOWNLOAD_PROMPT = '0'; WSL_UTF8 = '1'
    }
    foreach ($k in $quiet.Keys) { $psi.EnvironmentVariables[$k] = $quiet[$k] }
    foreach ($k in $Environment.Keys) { $psi.EnvironmentVariables[$k] = [string]$Environment[$k] }
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    try { [void]$p.Start() } catch { $r.error = $_.Exception.Message; return $r }
    try {
        $p.StandardInput.Close()
        $out = $p.StandardOutput.ReadToEndAsync()
        $err = $p.StandardError.ReadToEndAsync()
        if ($p.WaitForExit($TimeoutSeconds * 1000)) {
            $p.WaitForExit()
            $r.exitCode = $p.ExitCode
        }
        else {
            $r.timedOut = $true
            $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
            try { & $taskkill /T /F /PID $p.Id 2>&1 | Out-Null } catch { }
            [void]$p.WaitForExit(5000)
        }
        if ($out.Wait(5000)) { $r.stdout = $out.Result }
        if ($err.Wait(5000)) { $r.stderr = $err.Result }
    }
    catch { $r.error = $_.Exception.Message }
    finally { $p.Dispose() }
    return $r
}

function Get-InvFirstLine {
    <# First non-empty line of stdout, else stderr, trimmed and bounded. #>
    param($Result)
    foreach ($s in @($Result.stdout, $Result.stderr)) {
        $line = @(([string]$s) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) | Select-Object -First 1
        if ($line) { if ($line.Length -gt 200) { $line = $line.Substring(0, 200) }; return $line }
    }
    return $null
}

function Get-InvLines {
    param([string]$Text)
    return @(([string]$Text) -split "`r?`n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_.Trim() })
}

function Find-InvCommand {
    <# All runnable files for a command name on PATH, in PATH order (exe/cmd/bat/com only). #>
    param([Parameter(Mandatory)][string]$Name)
    return @(Get-Command -Name $Name -CommandType Application -All -ErrorAction SilentlyContinue |
            Where-Object { [System.IO.Path]::GetExtension($_.Source) -in '.exe', '.cmd', '.bat', '.com' } |
            ForEach-Object { $_.Source } | Select-Object -Unique)
}

# ------------------------------------------------------------------------------------------
# Probe and section runner
# ------------------------------------------------------------------------------------------

$script:InvIssues = New-Object System.Collections.ArrayList

function Invoke-InvProbe {
    <# Runs one probe; on failure records an issue for the current section and outputs nothing. #>
    param([Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)][scriptblock]$Script)
    try { & $Script }
    catch {
        $msg = $_.Exception.Message
        [void]$script:InvIssues.Add([ordered]@{ probe = $Label; error = (Protect-InvText $msg); elevationLikely = [bool]($msg -match '(?i)access (is )?denied|0x80041003|elevat|administrator') })
    }
}

function New-InvElevationNote {
    param([string]$Hint)
    $n = [ordered]@{ status = 'requires elevation' }
    if ($Hint) { $n.hint = $Hint }
    return $n
}

function Invoke-InvSection {
    <# Runs a collector and returns its data with a status record (ok / partial / failed). #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Collector)
    $script:InvIssues = New-Object System.Collections.ArrayList
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $data = $null
    $status = 'ok'
    try {
        $data = & $Collector
        if ($script:InvIssues.Count) { $status = 'partial' }
    }
    catch {
        $status = 'failed'
        [void]$script:InvIssues.Add([ordered]@{ probe = '(section)'; error = (Protect-InvText $_.Exception.Message); elevationLikely = $false })
    }
    $sw.Stop()
    return [pscustomobject]@{ Name = $Name; Status = $status; DurationMs = [int]$sw.ElapsedMilliseconds; Issues = @($script:InvIssues.ToArray()); Data = $data }
}

# ------------------------------------------------------------------------------------------
# File-system helpers
# ------------------------------------------------------------------------------------------

function Get-InvLinkTarget {
    param($Item)
    foreach ($n in 'LinkTarget', 'Target') {
        $p = $Item.PSObject.Properties[$n]
        if ($p) { try { $v = @($p.Value) | Select-Object -First 1; if ($v) { return [string]$v } } catch { } }
    }
    return $null
}

function Measure-InvFolder {
    <#
        Size and file count of a folder tree. Directory links (junctions, symlinks) are never
        followed; cloud-only placeholders (offline / recall-on-access) are counted separately.
    #>
    param([Parameter(Mandatory)][string]$Path, [int]$TimeoutSeconds = 300)
    $m = [ordered]@{ files = 0; bytes = [long]0; directories = 0; cloudOnlyFiles = 0; cloudOnlyBytes = [long]0; linksSkipped = 0; inaccessible = 0; truncated = $false; elapsedMs = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $offline = [int][System.IO.FileAttributes]::Offline -bor 0x400000   # RECALL_ON_DATA_ACCESS
    $stack = New-Object System.Collections.Stack
    $stack.Push((New-Object System.IO.DirectoryInfo($Path)))
    while ($stack.Count -gt 0) {
        if ($sw.Elapsed.TotalSeconds -gt $TimeoutSeconds) { $m.truncated = $true; break }
        $dir = $stack.Pop()
        try { $entries = $dir.GetFileSystemInfos() } catch { $m.inaccessible++; continue }
        foreach ($e in $entries) {
            $isDir = ($e.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0
            if ($isDir) {
                if (($e.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { $m.linksSkipped++; continue }
                $m.directories++
                $stack.Push($e)
            }
            elseif (([int]$e.Attributes -band $offline) -ne 0) { $m.cloudOnlyFiles++; $m.cloudOnlyBytes += $e.Length }
            else { $m.files++; $m.bytes += $e.Length }
        }
    }
    $m.elapsedMs = [int]$sw.ElapsedMilliseconds
    return $m
}

function Get-InvFolderEntry {
    <# Top-level entries of a folder (optionally measured). #>
    param([Parameter(Mandatory)][string]$Path, [switch]$DirectoriesOnly, [switch]$Measure, [int]$MeasureTimeoutSeconds = 300, [string[]]$Standard = @())
    $items = if ($DirectoriesOnly) { Get-ChildItem -LiteralPath $Path -Force -Directory -ErrorAction SilentlyContinue } else { Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue }
    foreach ($i in @($items)) {
        $isLink = ($i.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
        $e = [ordered]@{
            name = $i.Name
            kind = if ($i.PSIsContainer) { 'directory' } else { 'file' }
            hidden = ($i.Attributes -band [System.IO.FileAttributes]::Hidden) -ne 0
            system = ($i.Attributes -band [System.IO.FileAttributes]::System) -ne 0
            isLink = $isLink
            linkTarget = if ($isLink) { Get-InvLinkTarget $i } else { $null }
            lastWrite = $i.LastWriteTime
        }
        if (-not $i.PSIsContainer) { $e.bytes = $i.Length }
        if ($Standard.Count) { $e.standard = $i.Name -in $Standard }
        if ($Measure -and $i.PSIsContainer -and -not $isLink -and -not ($Standard.Count -and $e.standard)) {
            $e.measure = Measure-InvFolder -Path $i.FullName -TimeoutSeconds $MeasureTimeoutSeconds
        }
        $e
    }
}

# ------------------------------------------------------------------------------------------
# Collectors
# ------------------------------------------------------------------------------------------

function Get-InvSystem {
    param([hashtable]$Ctx)
    $d = [ordered]@{}
    $d.session = [ordered]@{
        computerName = $env:COMPUTERNAME; userName = $env:USERNAME; userDomain = $env:USERDOMAIN
        elevated = $Ctx.Elevated; psVersion = $PSVersionTable.PSVersion.ToString(); psEdition = $PSVersionTable.PSEdition
    }
    $d.os = Invoke-InvProbe 'os' {
        $os = Get-CimInstance Win32_OperatingSystem
        $cv = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        [ordered]@{
            caption = $os.Caption; version = $os.Version; build = $os.BuildNumber; ubr = Get-InvRegValue $cv 'UBR'
            displayVersion = Get-InvRegValue $cv 'DisplayVersion'; editionId = Get-InvRegValue $cv 'EditionID'
            architecture = $os.OSArchitecture; language = $os.OSLanguage; installDate = $os.InstallDate
            lastBoot = $os.LastBootUpTime; systemDrive = $os.SystemDrive; windowsDirectory = $os.WindowsDirectory
        }
    }
    $d.computer = Invoke-InvProbe 'computer' {
        Get-CimInstance Win32_ComputerSystem | Select-Object Manufacturer, Model, SystemFamily, SystemSKUNumber, PCSystemType,
        TotalPhysicalMemory, NumberOfProcessors, NumberOfLogicalProcessors, PartOfDomain, Domain, Workgroup, HypervisorPresent
    }
    $d.bios = Invoke-InvProbe 'bios' { Get-CimInstance Win32_BIOS | Select-Object Manufacturer, SMBIOSBIOSVersion, ReleaseDate, SerialNumber }
    $d.baseboard = Invoke-InvProbe 'baseboard' { Get-CimInstance Win32_BaseBoard | Select-Object Manufacturer, Product, Version }
    $d.processors = @(Invoke-InvProbe 'processors' {
            Get-CimInstance Win32_Processor | Select-Object Name, Manufacturer, NumberOfCores, NumberOfLogicalProcessors, MaxClockSpeed, L3CacheSize, VirtualizationFirmwareEnabled
        })
    $d.memoryModules = @(Invoke-InvProbe 'memoryModules' {
            Get-CimInstance Win32_PhysicalMemory | Select-Object DeviceLocator, Manufacturer, @{ n = 'PartNumber'; e = { "$($_.PartNumber)".Trim() } }, Capacity, Speed, ConfiguredClockSpeed, FormFactor
        })
    $d.firmware = Invoke-InvProbe 'firmware' {
        $fw = Get-InvRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control' 'PEFirmwareType'
        $sb = Get-InvRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' 'UEFISecureBootEnabled'
        $type = if ($env:firmware_type) { $env:firmware_type } else { switch ($fw) { 1 { 'Legacy' } 2 { 'UEFI' } default { $null } } }
        [ordered]@{
            type = $type
            secureBoot = if ($null -eq $sb) { $null } else { [bool]$sb }
        }
    }
    $d.tpm = if ($Ctx.Elevated) {
        Invoke-InvProbe 'tpm' {
            $t = Get-CimInstance -Namespace 'root/cimv2/Security/MicrosoftTpm' -ClassName Win32_Tpm
            if ($t) { $t | Select-Object IsActivated_InitialValue, IsEnabled_InitialValue, IsOwned_InitialValue, SpecVersion, ManufacturerVersion } else { [ordered]@{ present = $false } }
        }
    } else { New-InvElevationNote }
    $d.locale = Invoke-InvProbe 'locale' {
        [ordered]@{ timeZone = (Get-TimeZone).Id; culture = (Get-Culture).Name; uiCulture = (Get-UICulture).Name }
    }
    return $d
}

function Get-InvHardware {
    param([hashtable]$Ctx)
    $d = [ordered]@{}
    $d.videoControllers = @(Invoke-InvProbe 'videoControllers' {
            Get-CimInstance Win32_VideoController | Select-Object Name, AdapterCompatibility, DriverVersion, DriverDate, AdapterRAM, CurrentHorizontalResolution, CurrentVerticalResolution, Status
        })
    $d.physicalDisks = @(Invoke-InvProbe 'physicalDisks' {
            Get-PhysicalDisk | Select-Object DeviceId, FriendlyName, MediaType, BusType, Size, HealthStatus, OperationalStatus, @{ n = 'SerialNumber'; e = { "$($_.SerialNumber)".Trim() } }
        })
    $d.diskDrives = @(Invoke-InvProbe 'diskDrives' {
            Get-CimInstance Win32_DiskDrive | Select-Object Index, Model, InterfaceType, MediaType, Size, Partitions, Status, FirmwareRevision
        })
    $d.networkAdapters = @(Invoke-InvProbe 'networkAdapters' {
            Get-NetAdapter | Select-Object Name, InterfaceDescription, Status, LinkSpeed, MacAddress, Virtual, HardwareInterface, DriverProvider, DriverVersion, DriverDate
        })
    $d.batteries = @(Invoke-InvProbe 'batteries' {
            Get-CimInstance Win32_Battery | Select-Object Name, DeviceID, Chemistry, DesignCapacity, FullChargeCapacity, EstimatedChargeRemaining, BatteryStatus
        })
    $d.problemDevices = @(Invoke-InvProbe 'problemDevices' {
            Get-CimInstance Win32_PnPEntity -Filter 'ConfigManagerErrorCode <> 0' | Select-Object Name, PNPClass, Manufacturer, DeviceID, ConfigManagerErrorCode, Status
        })
    return $d
}

function Get-InvDrivers {
    param([hashtable]$Ctx)
    $d = [ordered]@{}
    $d.drivers = @(Invoke-InvProbe 'signedDrivers' {
            Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.DeviceName } |
                Select-Object DeviceName, DeviceClass, Manufacturer, DriverProviderName, DriverVersion, DriverDate, InfName, IsSigned, Signer, DeviceID |
                Sort-Object DeviceClass, DeviceName
        })
    $d.thirdPartyProviders = @($d.drivers | Where-Object { $_.DriverProviderName -and $_.DriverProviderName -ne 'Microsoft' } |
            Group-Object DriverProviderName | Sort-Object Count -Descending | ForEach-Object { [ordered]@{ provider = $_.Name; drivers = $_.Count } })
    return $d
}

function Get-InvEnvironmentScope {
    param([Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][string]$KeyPath)
    $vars = New-Object System.Collections.ArrayList
    $path = @()
    $k = Get-Item -LiteralPath $KeyPath -ErrorAction Stop
    foreach ($n in ($k.GetValueNames() | Sort-Object)) {
        if (-not $n) { continue }
        $raw = [string]$k.GetValue($n, $null, 'DoNotExpandEnvironmentNames')
        if ($n -eq 'Path') {
            $path = @($raw -split ';' | Where-Object { $_ } | ForEach-Object {
                    $x = [Environment]::ExpandEnvironmentVariables($_)
                    [ordered]@{ entry = $_; expanded = $x; exists = (Test-Path -LiteralPath $x) }
                })
            continue
        }
        [void]$vars.Add([ordered]@{ name = $n; value = (Protect-InvEnvValue -Name $n -Value $raw) })
    }
    return [ordered]@{ scope = $Scope; variables = $vars.ToArray(); path = $path }
}

function Get-InvWindows {
    param([hashtable]$Ctx)
    $d = [ordered]@{}
    $d.hotfixes = @(Invoke-InvProbe 'hotfixes' { Get-CimInstance Win32_QuickFixEngineering | Select-Object HotFixID, Description, InstalledOn })
    $d.optionalFeatures = @(Invoke-InvProbe 'optionalFeatures' { Get-CimInstance Win32_OptionalFeature -Filter 'InstallState = 1' | ForEach-Object { $_.Name } | Sort-Object })
    $d.capabilities = if ($Ctx.Elevated) {
        @(Invoke-InvProbe 'capabilities' { Get-WindowsCapability -Online | Where-Object { "$($_.State)" -eq 'Installed' } | ForEach-Object { $_.Name } | Sort-Object })
    } else { New-InvElevationNote }
    $d.services = @(Invoke-InvProbe 'services' {
            Get-CimInstance Win32_Service | Sort-Object Name | ForEach-Object {
                [ordered]@{ name = $_.Name; displayName = $_.DisplayName; state = $_.State; startMode = $_.StartMode; startName = $_.StartName; pathName = (Protect-InvText $_.PathName) }
            }
        })
    $d.scheduledTasks = @(Invoke-InvProbe 'scheduledTasks' {
            Get-ScheduledTask | Where-Object { $_.TaskPath -notlike '\Microsoft\*' } | ForEach-Object {
                $exec = @(foreach ($a in @($_.Actions)) { if ($a.PSObject.Properties['Execute'] -and $a.Execute) { $a.Execute } })
                [ordered]@{ path = $_.TaskPath; name = $_.TaskName; state = "$($_.State)"; author = (Protect-InvText $_.Author); execute = $exec }
            }
        })
    $d.startup = @(Invoke-InvProbe 'startup' {
            Get-CimInstance Win32_StartupCommand | ForEach-Object { [ordered]@{ name = $_.Name; location = $_.Location; user = $_.User; command = (Protect-InvText $_.Command) } }
        })
    $d.environment = @(
        Invoke-InvProbe 'environment.machine' { Get-InvEnvironmentScope -Scope 'machine' -KeyPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' }
        Invoke-InvProbe 'environment.user' { Get-InvEnvironmentScope -Scope 'user' -KeyPath 'HKCU:\Environment' }
    )
    $d.executionPolicy = @(Invoke-InvProbe 'executionPolicy' { Get-ExecutionPolicy -List | ForEach-Object { [ordered]@{ scope = "$($_.Scope)"; policy = "$($_.ExecutionPolicy)" } } })
    $d.defender = Invoke-InvProbe 'defender' {
        Get-MpComputerStatus | Select-Object AMServiceEnabled, AntivirusEnabled, RealTimeProtectionEnabled, IsTamperProtected, AMProductVersion, AntivirusSignatureLastUpdated, QuickScanEndTime, FullScanEndTime
    }
    $d.securityProducts = @(Invoke-InvProbe 'securityProducts' {
            foreach ($c in 'AntiVirusProduct', 'FirewallProduct', 'AntiSpywareProduct') {
                Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName $c -ErrorAction SilentlyContinue |
                    ForEach-Object { [ordered]@{ kind = $c; name = $_.displayName; productState = $_.productState } }
            }
        })
    $d.firewallProfiles = @(Invoke-InvProbe 'firewallProfiles' { Get-NetFirewallProfile | ForEach-Object { [ordered]@{ name = $_.Name; enabled = "$($_.Enabled)" } } })
    $d.powerScheme = Invoke-InvProbe 'powerScheme' {
        $r = Invoke-InvCommand -FilePath (Join-Path $env:SystemRoot 'System32\powercfg.exe') -Arguments '/getactivescheme' -TimeoutSeconds $Ctx.Timeout
        Get-InvFirstLine $r
    }
    $d.wsl = Invoke-InvProbe 'wsl' {
        $exe = Join-Path $env:SystemRoot 'System32\wsl.exe'
        if (-not (Test-Path -LiteralPath $exe)) { [ordered]@{ present = $false } }
        else {
            $r = Invoke-InvCommand -FilePath $exe -Arguments '--list', '--verbose' -TimeoutSeconds $Ctx.Timeout
            [ordered]@{ present = $true; exitCode = $r.exitCode; timedOut = $r.timedOut; distributions = @(Get-InvLines ($r.stdout -replace "`0", '')) }
        }
    }
    $d.settings = Invoke-InvProbe 'settings' {
        [ordered]@{
            longPathsEnabled = Get-InvRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' 'LongPathsEnabled'
            developerMode = Get-InvRegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock' 'AllowDevelopmentWithoutDevLicense'
            uacEnabled = Get-InvRegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'EnableLUA'
            fastStartup = Get-InvRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' 'HiberbootEnabled'
            remoteDesktopDenied = Get-InvRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' 'fDenyTSConnections'
        }
    }
    return $d
}

function Get-InvAppxPackage {
    <# Store/MSIX packages for the current user, excluding frameworks and system packages. #>
    try { $all = @(Get-AppxPackage -ErrorAction Stop) }
    catch {
        if ($PSVersionTable.PSEdition -ne 'Core') { throw }
        Import-Module Appx -UseWindowsPowerShell -WarningAction SilentlyContinue -ErrorAction Stop
        $all = @(Get-AppxPackage -ErrorAction Stop)
    }
    $all | Where-Object { -not $_.IsFramework -and "$($_.SignatureKind)" -ne 'System' } | Sort-Object Name | ForEach-Object {
        [ordered]@{ name = $_.Name; version = "$($_.Version)"; publisher = $_.Publisher; familyName = $_.PackageFamilyName; signatureKind = "$($_.SignatureKind)"; nonRemovable = $_.NonRemovable }
    }
}

function Get-InvApplications {
    param([hashtable]$Ctx)
    $d = [ordered]@{}
    $d.installed = @(Invoke-InvProbe 'installed' {
            $roots = @(
                @{ path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; scope = 'machine'; arch = 'x64' }
                @{ path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; scope = 'machine'; arch = 'x86' }
                @{ path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; scope = 'user'; arch = $null }
            )
            $apps = foreach ($root in $roots) {
                foreach ($k in @(Get-ChildItem -LiteralPath $root.path -ErrorAction SilentlyContinue)) {
                    $name = $k.GetValue('DisplayName')
                    if (-not $name -or $k.GetValue('ParentKeyName')) { continue }
                    [ordered]@{
                        name = [string]$name; version = $k.GetValue('DisplayVersion'); publisher = $k.GetValue('Publisher')
                        installDate = $k.GetValue('InstallDate'); installLocation = $k.GetValue('InstallLocation'); estimatedSizeKB = $k.GetValue('EstimatedSize')
                        systemComponent = ($k.GetValue('SystemComponent') -eq 1); windowsInstaller = ($k.GetValue('WindowsInstaller') -eq 1)
                        scope = $root.scope; architecture = $root.arch; key = $k.PSChildName
                    }
                }
            }
            @($apps) | Sort-Object { $_.name }
        })
    $d.storePackages = @(Invoke-InvProbe 'storePackages' { Get-InvAppxPackage })
    $d.winget = if (-not $Ctx.Winget) { [ordered]@{ status = 'not requested (use -Winget)' } } else {
        Invoke-InvProbe 'winget' {
            $exe = @(Find-InvCommand 'winget') | Select-Object -First 1
            if (-not $exe) { [ordered]@{ status = 'winget not found' } }
            else {
                $file = Join-Path $Ctx.Bundle 'winget-export.json'
                $r = Invoke-InvCommand -FilePath $exe -Arguments 'export', '-o', $file, '--include-versions', '--accept-source-agreements', '--disable-interactivity' -TimeoutSeconds ([Math]::Max($Ctx.Timeout, 300))
                $count = $null
                if (Test-Path -LiteralPath $file) {
                    try { $count = @((Get-Content -LiteralPath $file -Raw | ConvertFrom-Json).Sources | ForEach-Object { @($_.Packages) }).Count } catch { }
                }
                [ordered]@{ status = if (Test-Path -LiteralPath $file) { 'exported' } else { 'failed' }; file = 'winget-export.json'; packages = $count; exitCode = $r.exitCode; timedOut = $r.timedOut; messages = @(Get-InvLines $r.stderr | Select-Object -First 50) }
            }
        }
    }
    return $d
}

# Generic list of common developer tools. Args $null = presence only (the tool's version
# command is slow or contacts the network; its version is in the applications section).
$InvToolProbes = @(
    @{ n = 'git'; a = @('--version') }, @{ n = 'gh'; a = @('--version') }, @{ n = 'pwsh'; a = @('--version') }
    @{ n = 'winget'; a = @('--version') }, @{ n = 'choco'; a = @('--version') }, @{ n = 'scoop'; a = $null }
    @{ n = 'node'; a = @('--version') }, @{ n = 'npm'; a = @('--version') }, @{ n = 'pnpm'; a = @('--version') }, @{ n = 'yarn'; a = @('--version') }
    @{ n = 'bun'; a = @('--version') }, @{ n = 'deno'; a = @('--version') }, @{ n = 'nvm'; a = @('version') }, @{ n = 'volta'; a = @('--version') }, @{ n = 'fnm'; a = @('--version') }
    @{ n = 'python'; a = @('--version') }, @{ n = 'py'; a = @('--version') }, @{ n = 'pip'; a = @('--version') }, @{ n = 'pipx'; a = @('--version') }
    @{ n = 'uv'; a = @('--version') }, @{ n = 'conda'; a = @('--version') }
    @{ n = 'dotnet'; a = @('--version') }, @{ n = 'java'; a = @('-version') }, @{ n = 'go'; a = @('version') }
    @{ n = 'rustup'; a = @('--version') }, @{ n = 'rustc'; a = @('--version') }, @{ n = 'cargo'; a = @('--version') }
    @{ n = 'ruby'; a = @('--version') }, @{ n = 'perl'; a = @('--version') }, @{ n = 'php'; a = @('--version') }
    @{ n = 'cmake'; a = @('--version') }, @{ n = 'make'; a = @('--version') }
    @{ n = 'docker'; a = @('--version') }, @{ n = 'podman'; a = @('--version') }, @{ n = 'kubectl'; a = @('version', '--client') }
    @{ n = 'helm'; a = @('version', '--short') }, @{ n = 'terraform'; a = @('-version') }
    @{ n = 'aws'; a = @('--version') }, @{ n = 'az'; a = $null }, @{ n = 'gcloud'; a = $null }
    @{ n = 'claude'; a = @('--version') }
    @{ n = 'ssh'; a = @('-V') }, @{ n = 'gpg'; a = @('--version') }, @{ n = 'curl'; a = @('--version') }, @{ n = 'openssl'; a = @('version') }, @{ n = '7z'; a = $null }
)

function Get-InvTool {
    param([Parameter(Mandatory)][string]$Name, [AllowNull()][string[]]$Arguments, [int]$TimeoutSeconds = 30)
    $paths = @(Find-InvCommand $Name)
    $t = [ordered]@{ name = $Name; found = [bool]$paths.Count; paths = $paths; version = $null }
    if (-not $paths.Count) { return $t }
    $t.appExecutionAlias = $paths[0] -like '*\Microsoft\WindowsApps\*'
    if ($null -ne $Arguments) {
        $r = Invoke-InvCommand -FilePath $paths[0] -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
        $t.version = Get-InvFirstLine $r
        $t.exitCode = $r.exitCode
        if ($r.timedOut) { $t.timedOut = $true }
        if ($r.error) { $t.error = $r.error }
    }
    return $t
}

function Get-InvDevTools {
    param([hashtable]$Ctx)
    $d = [ordered]@{}
    $probes = @($InvToolProbes) + @($Ctx.ExtraTools | Where-Object { $_ } | ForEach-Object { @{ n = $_; a = @('--version') } })
    $d.tools = @(foreach ($p in $probes) { Invoke-InvProbe "tool.$($p.n)" { Get-InvTool -Name $p.n -Arguments $p.a -TimeoutSeconds $Ctx.Timeout } })
    $found = @{}
    foreach ($t in $d.tools) { if ($t -and $t.found) { $found[$t.name] = $t.paths[0] } }
    function Invoke-InvToolLines([string]$Tool, [string[]]$Arguments) {
        if (-not $found.ContainsKey($Tool)) { return }
        $r = Invoke-InvCommand -FilePath $found[$Tool] -Arguments $Arguments -TimeoutSeconds $Ctx.Timeout
        if ($r.timedOut) { throw "$Tool $($Arguments -join ' ') timed out" }
        Get-InvLines $r.stdout
    }
    $d.dotnetSdks = @(Invoke-InvProbe 'dotnetSdks' { Invoke-InvToolLines 'dotnet' '--list-sdks' })
    $d.dotnetRuntimes = @(Invoke-InvProbe 'dotnetRuntimes' { Invoke-InvToolLines 'dotnet' '--list-runtimes' })
    $d.dotnetGlobalTools = @(Invoke-InvProbe 'dotnetGlobalTools' { Invoke-InvToolLines 'dotnet' 'tool', 'list', '--global' | Select-Object -Skip 2 })
    $d.pythonInstalls = @(Invoke-InvProbe 'pythonInstalls' { Invoke-InvToolLines 'py' '--list-paths' })
    $d.rustToolchains = @(Invoke-InvProbe 'rustToolchains' { Invoke-InvToolLines 'rustup' 'toolchain', 'list' })
    $d.npmGlobalPackages = @(Invoke-InvProbe 'npmGlobalPackages' {
            if ($found.ContainsKey('npm')) {
                $r = Invoke-InvCommand -FilePath $found['npm'] -Arguments 'ls', '--global', '--depth=0', '--json' -TimeoutSeconds $Ctx.Timeout
                if (-not "$($r.stdout)".Trim()) { throw "npm ls produced no output (exit $($r.exitCode))" }
                $j = $r.stdout | ConvertFrom-Json
                if ($j.PSObject.Properties['dependencies']) { foreach ($p in $j.dependencies.PSObject.Properties) { [ordered]@{ name = $p.Name; version = $p.Value.version } } }
            }
        })
    $d.gitSettings = Invoke-InvProbe 'gitSettings' {
        if ($found.ContainsKey('git')) {
            $s = [ordered]@{}
            foreach ($k in 'init.defaultBranch', 'core.autocrlf', 'core.longpaths', 'core.editor', 'pull.rebase') {
                $s[$k] = Get-InvFirstLine (Invoke-InvCommand -FilePath $found['git'] -Arguments 'config', '--global', '--get', $k -TimeoutSeconds $Ctx.Timeout)
            }
            $s
        }
    }
    $d.powershellModules = Invoke-InvProbe 'powershellModules' {
        $system = @($PSHOME, $env:SystemRoot) | Where-Object { $_ }
        $mods = Get-Module -ListAvailable | Where-Object { $b = $_.ModuleBase; -not @($system | Where-Object { $b -like "$_\*" }).Count }
        [ordered]@{
            edition = $PSVersionTable.PSEdition
            modules = @($mods | Group-Object Name | Sort-Object Name | ForEach-Object {
                    $base = @($_.Group)[0].ModuleBase
                    [ordered]@{ name = $_.Name; versions = @($_.Group | ForEach-Object { "$($_.Version)" } | Select-Object -Unique); scope = if ($base -like "$($Ctx.ProfileRoot)\*") { 'user' } else { 'allUsers' } }
                })
        }
    }
    return $d
}

$InvStandardRootFolders = @('$Recycle.Bin', '$WinREAgent', '$SysReset', '$Windows.~BT', '$Windows.~WS', 'Config.Msi', 'Documents and Settings', 'OneDriveTemp', 'PerfLogs',
    'Program Files', 'Program Files (x86)', 'ProgramData', 'Recovery', 'System Volume Information', 'Users', 'Windows', 'Windows.old', 'inetpub', 'Intel', 'AMD', 'NVIDIA', 'DRIVERS', 'ESD', 'XboxGames')

function Get-InvBitLockerState {
    param([Parameter(Mandatory)][string]$Drive)
    $shell = New-Object -ComObject Shell.Application
    $v = $shell.NameSpace(17).ParseName("$Drive\").ExtendedProperty('System.Volume.BitLockerProtection')
    $label = switch ($v) { 1 { 'on' } 2 { 'off' } 3 { 'encrypting' } 4 { 'decrypting' } 5 { 'suspended' } 6 { 'on (locked)' } default { 'unknown' } }
    return [ordered]@{ raw = $v; state = $label }
}

function Get-InvStorage {
    param([hashtable]$Ctx)
    $d = [ordered]@{}
    $d.volumes = @(Invoke-InvProbe 'volumes' {
            Get-CimInstance Win32_LogicalDisk | ForEach-Object {
                $v = [ordered]@{
                    drive = $_.DeviceID
                    type = switch ($_.DriveType) { 2 { 'removable' } 3 { 'fixed' } 4 { 'network' } 5 { 'optical' } 6 { 'ramdisk' } default { 'unknown' } }
                    label = $_.VolumeName; fileSystem = $_.FileSystem; size = $_.Size; free = $_.FreeSpace; networkPath = $_.ProviderName
                }
                if ($_.Size) { $v.freePercent = [Math]::Round(100.0 * $_.FreeSpace / $_.Size, 1) }
                if ($_.DriveType -eq 3) { $drive = $_.DeviceID; $v.bitLocker = Invoke-InvProbe "bitLocker.$drive" { Get-InvBitLockerState $drive } }
                $v
            }
        })
    $d.bitLockerDetail = if ($Ctx.Elevated) {
        @(Invoke-InvProbe 'bitLockerDetail' {
                Get-BitLockerVolume | ForEach-Object {
                    # Protector types only; recovery passwords and keys are never read.
                    [ordered]@{ mountPoint = $_.MountPoint; volumeStatus = "$($_.VolumeStatus)"; protectionStatus = "$($_.ProtectionStatus)"; encryptionMethod = "$($_.EncryptionMethod)"; encryptionPercentage = $_.EncryptionPercentage; keyProtectorTypes = @($_.KeyProtector | ForEach-Object { "$($_.KeyProtectorType)" }) }
                }
            })
    } else { New-InvElevationNote 'BitLocker protector types and recovery-key presence need an elevated session.' }
    $d.partitions = @(Invoke-InvProbe 'partitions' {
            Get-Partition | Select-Object DiskNumber, PartitionNumber, DriveLetter, Size, Type, GptType, IsBoot, IsSystem, IsHidden
        })
    $d.shares = @(Invoke-InvProbe 'shares' { Get-CimInstance Win32_Share | Select-Object Name, Path, Description, Type })
    $d.persistentNetworkDrives = @(Invoke-InvProbe 'persistentNetworkDrives' {
            foreach ($k in @(Get-ChildItem -LiteralPath 'HKCU:\Network' -ErrorAction SilentlyContinue)) { [ordered]@{ drive = $k.PSChildName; remotePath = $k.GetValue('RemotePath') } }
        })
    $d.rootFolders = @(foreach ($v in @($d.volumes | Where-Object { $_ -and $_.type -eq 'fixed' })) {
            $drive = $v.drive
            Invoke-InvProbe "rootFolders.$drive" {
                [ordered]@{ drive = $drive; folders = @(Get-InvFolderEntry -Path "$drive\" -DirectoriesOnly -Measure:$Ctx.Measure -MeasureTimeoutSeconds $Ctx.MeasureTimeout -Standard $InvStandardRootFolders) }
            }
        })
    $d.userProfiles = @(Invoke-InvProbe 'userProfiles' {
            Get-CimInstance Win32_UserProfile | Where-Object { -not $_.Special } | Select-Object LocalPath, LastUseTime, Loaded, RoamingConfigured
        })
    return $d
}

$InvKnownFolders = [ordered]@{
    Desktop = 'Desktop'; Documents = 'Personal'; Downloads = '{374DE290-123F-4565-9164-39C4925E467B}'
    Pictures = 'My Pictures'; Music = 'My Music'; Videos = 'My Video'; Favorites = 'Favorites'
}

function Get-InvUserProfile {
    param([hashtable]$Ctx)
    $root = $Ctx.ProfileRoot
    $d = [ordered]@{ profileRoot = $root }
    $d.knownFolders = @(Invoke-InvProbe 'knownFolders' {
            $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
            foreach ($name in $InvKnownFolders.Keys) {
                $p = Get-InvRegValue $key $InvKnownFolders[$name]
                [ordered]@{
                    name = $name; path = $p; exists = [bool]($p -and (Test-Path -LiteralPath $p))
                    redirected = [bool]($p -and $p -notlike "$root\*")
                    oneDrive = [bool]($p -and $p -match '\\OneDrive( - [^\\]+)?(\\|$)')
                }
            }
        })
    $d.topLevel = @(Invoke-InvProbe 'topLevel' { Get-InvFolderEntry -Path $root -Measure:$Ctx.Measure -MeasureTimeoutSeconds $Ctx.MeasureTimeout -Standard @('AppData') })
    $d.appData = [ordered]@{}
    foreach ($sub in 'Roaming', 'Local', 'LocalLow') {
        $p = [System.IO.Path]::Combine($root, 'AppData', $sub)
        $d.appData[$sub] = @(Invoke-InvProbe "appData.$sub" { @(Get-ChildItem -LiteralPath $p -Force -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object) })
    }
    return $d
}

# Generic sync clients: process names and folders (relative to the profile root) that reveal them.
$InvSyncClients = @(
    @{ name = 'OneDrive'; processes = @('OneDrive'); paths = @('AppData\Local\Microsoft\OneDrive\OneDrive.exe') }
    @{ name = 'Dropbox'; processes = @('Dropbox'); paths = @('AppData\Local\Dropbox\info.json', 'AppData\Roaming\Dropbox\info.json') }
    @{ name = 'Google Drive'; processes = @('GoogleDriveFS'); paths = @('AppData\Local\Google\DriveFS') }
    @{ name = 'iCloud'; processes = @('iCloudDrive', 'iCloudServices', 'iCloudHome'); paths = @('iCloudDrive', 'Apple\iCloudDrive') }
    @{ name = 'Box'; processes = @('Box', 'BoxSync'); paths = @('Box', 'AppData\Local\Box') }
    @{ name = 'Nextcloud'; processes = @('nextcloud'); paths = @('AppData\Roaming\Nextcloud') }
    @{ name = 'ownCloud'; processes = @('owncloud'); paths = @('AppData\Roaming\ownCloud') }
    @{ name = 'pCloud'; processes = @('pCloud'); paths = @('AppData\Roaming\pCloud') }
    @{ name = 'MEGA'; processes = @('MEGAsync'); paths = @('AppData\Local\MEGAsync') }
    @{ name = 'Syncthing'; processes = @('syncthing'); paths = @('AppData\Local\Syncthing') }
    @{ name = 'Synology Drive'; processes = @('cloud-drive-ui', 'cloud-drive-daemon'); paths = @('AppData\Local\SynologyDrive') }
)

function Get-InvSync {
    param([hashtable]$Ctx)
    $root = $Ctx.ProfileRoot
    $d = [ordered]@{}
    $running = @(Invoke-InvProbe 'processes' { Get-Process | ForEach-Object { $_.ProcessName } | Select-Object -Unique })
    $d.clients = @(foreach ($c in $InvSyncClients) {
            $present = @($c.paths | Where-Object { Test-Path -LiteralPath ([System.IO.Path]::Combine($root, $_)) })
            $proc = @($c.processes | Where-Object { $_ -in $running })
            if ($present.Count -or $proc.Count) { [ordered]@{ name = $c.name; running = [bool]$proc.Count; evidence = @($present) } }
        })
    $d.oneDriveAccounts = @(Invoke-InvProbe 'oneDriveAccounts' {
            foreach ($k in @(Get-ChildItem -LiteralPath 'HKCU:\Software\Microsoft\OneDrive\Accounts' -ErrorAction SilentlyContinue)) {
                $folder = $k.GetValue('UserFolder')
                if ($folder) { [ordered]@{ account = $k.PSChildName; folder = $folder; exists = (Test-Path -LiteralPath $folder) } }
            }
        })
    $d.dropboxFolders = @(Invoke-InvProbe 'dropboxFolders' {
            foreach ($rel in 'AppData\Local\Dropbox\info.json', 'AppData\Roaming\Dropbox\info.json') {
                $f = [System.IO.Path]::Combine($root, $rel)
                if (Test-Path -LiteralPath $f) {
                    $j = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
                    foreach ($p in $j.PSObject.Properties) { if ($p.Value.PSObject.Properties['path']) { [ordered]@{ account = $p.Name; folder = $p.Value.path } } }
                }
            }
        })
    return $d
}

# Credential-bearing locations, relative to the profile root. Only presence is recorded.
$InvCredentialFiles = @(
    @{ p = '.git-credentials'; c = 'git'; plaintext = $true }, @{ p = '.gitconfig'; c = 'git'; plaintext = $false }
    @{ p = '.netrc'; c = 'netrc'; plaintext = $true }, @{ p = '_netrc'; c = 'netrc'; plaintext = $true }
    @{ p = '.gnupg'; c = 'gpg'; plaintext = $false }, @{ p = 'AppData\Roaming\gnupg'; c = 'gpg'; plaintext = $false }
    @{ p = '.config\gh\hosts.yml'; c = 'github-cli'; plaintext = $false }, @{ p = 'AppData\Roaming\GitHub CLI\hosts.yml'; c = 'github-cli'; plaintext = $false }
    @{ p = '.aws\credentials'; c = 'aws'; plaintext = $true }, @{ p = '.aws\config'; c = 'aws'; plaintext = $false }
    @{ p = '.azure'; c = 'azure'; plaintext = $false }, @{ p = 'AppData\Roaming\gcloud'; c = 'gcloud'; plaintext = $false }
    @{ p = '.kube\config'; c = 'kubernetes'; plaintext = $true }, @{ p = '.docker\config.json'; c = 'docker'; plaintext = $false }
    @{ p = '.npmrc'; c = 'npm'; plaintext = $true }, @{ p = '.pypirc'; c = 'python'; plaintext = $true }
    @{ p = 'AppData\Roaming\NuGet\NuGet.Config'; c = 'nuget'; plaintext = $false }, @{ p = '.m2\settings.xml'; c = 'maven'; plaintext = $false }
    @{ p = '.terraform.d\credentials.tfrc.json'; c = 'terraform'; plaintext = $true }, @{ p = 'AppData\Roaming\terraform.d\credentials.tfrc.json'; c = 'terraform'; plaintext = $true }
    @{ p = '.vault-token'; c = 'vault'; plaintext = $true }
    @{ p = 'AppData\Roaming\rclone\rclone.conf'; c = 'rclone'; plaintext = $false }, @{ p = '.config\rclone\rclone.conf'; c = 'rclone'; plaintext = $false }
    @{ p = 'AppData\Local\1Password'; c = 'password-manager'; plaintext = $false }, @{ p = 'AppData\Roaming\Bitwarden'; c = 'password-manager'; plaintext = $false }
    @{ p = 'AppData\Roaming\KeePass'; c = 'password-manager'; plaintext = $false }, @{ p = 'AppData\Roaming\KeePassXC'; c = 'password-manager'; plaintext = $false }
)

function Get-InvCredentialFile {
    <# Presence of known credential files and folders under a profile root. Never reads them. #>
    param([Parameter(Mandatory)][string]$ProfileRoot)
    foreach ($f in $InvCredentialFiles) {
        $full = [System.IO.Path]::Combine($ProfileRoot, $f.p)
        $item = Get-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
        if ($item) {
            [ordered]@{ path = "~\$($f.p)"; category = $f.c; kind = if ($item.PSIsContainer) { 'directory' } else { 'file' }; plaintextSecretsLikely = $f.plaintext; lastWrite = $item.LastWriteTime }
        }
    }
}

function Get-InvSshDirectory {
    <# Names and roles of entries in ~/.ssh. Key contents are never read. #>
    param([Parameter(Mandatory)][string]$ProfileRoot)
    $dir = [System.IO.Path]::Combine($ProfileRoot, '.ssh')
    if (-not (Test-Path -LiteralPath $dir)) { return [ordered]@{ present = $false } }
    $files = @(Get-ChildItem -LiteralPath $dir -Force -File -ErrorAction SilentlyContinue)
    $names = @($files | ForEach-Object { $_.Name })
    $entries = foreach ($f in $files) {
        $role = switch -Regex ($f.Name) {
            '\.pub$' { 'public key'; break }
            '^known_hosts(\.old)?$' { 'known hosts'; break }
            '^authorized_keys$' { 'authorized keys'; break }
            '^config$' { 'client config'; break }
            default { if ("$($f.Name).pub" -in $names -or $f.Name -like 'id_*') { 'private key (likely)' } else { 'other' } }
        }
        [ordered]@{ name = $f.Name; role = $role; lastWrite = $f.LastWriteTime }
    }
    return [ordered]@{ present = $true; entries = @($entries) }
}

$InvCredentialManagerSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
namespace DGInventory {
    public static class CredentialList {
        [StructLayout(LayoutKind.Sequential)]
        private struct CREDENTIAL {
            public int Flags; public int Type; public IntPtr TargetName; public IntPtr Comment;
            public long LastWritten; public int CredentialBlobSize; public IntPtr CredentialBlob;
            public int Persist; public int AttributeCount; public IntPtr Attributes; public IntPtr TargetAlias; public IntPtr UserName;
        }
        [DllImport("advapi32.dll", EntryPoint = "CredEnumerateW", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CredEnumerate(string filter, int flags, out int count, out IntPtr credentials);
        [DllImport("advapi32.dll")]
        private static extern void CredFree(IntPtr buffer);
        // Target metadata only: the secret blob and user name are never read.
        public static List<object[]> Read() {
            var result = new List<object[]>();
            int count; IntPtr list;
            if (!CredEnumerate(null, 0, out count, out list)) {
                int err = Marshal.GetLastWin32Error();
                if (err == 1168) return result; // ERROR_NOT_FOUND: no credentials
                throw new InvalidOperationException("CredEnumerate failed with Win32 error " + err);
            }
            try {
                for (int i = 0; i < count; i++) {
                    IntPtr p = Marshal.ReadIntPtr(list, i * IntPtr.Size);
                    CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
                    result.Add(new object[] { c.Type, c.Persist, Marshal.PtrToStringUni(c.TargetName), DateTime.FromFileTimeUtc(c.LastWritten) });
                }
            } finally { CredFree(list); }
            return result;
        }
    }
}
'@

function Get-InvCredentialManager {
    if (-not ('DGInventory.CredentialList' -as [type])) { Add-Type -TypeDefinition $InvCredentialManagerSource }
    $types = @{ 1 = 'generic'; 2 = 'domain password'; 3 = 'domain certificate'; 4 = 'domain visible password'; 5 = 'generic certificate'; 6 = 'domain extended' }
    $persist = @{ 1 = 'session'; 2 = 'local machine'; 3 = 'enterprise' }
    foreach ($c in [DGInventory.CredentialList]::Read()) {
        [ordered]@{ type = $types[[int]$c[0]]; persist = $persist[[int]$c[1]]; target = (Protect-InvText ([string]$c[2])); lastWritten = $c[3] }
    }
}

function Get-InvCredentials {
    param([hashtable]$Ctx)
    $root = $Ctx.ProfileRoot
    $d = [ordered]@{ note = 'Presence and metadata only. No secret, key or token content is read.' }
    $d.credentialManager = @(Invoke-InvProbe 'credentialManager' { Get-InvCredentialManager | Sort-Object { $_.target } })
    $d.files = @(Invoke-InvProbe 'files' { Get-InvCredentialFile -ProfileRoot $root })
    $d.ssh = Invoke-InvProbe 'ssh' { Get-InvSshDirectory -ProfileRoot $root }
    $d.sshAgent = Invoke-InvProbe 'sshAgent' {
        $s = Get-Service -Name 'ssh-agent' -ErrorAction SilentlyContinue
        if ($s) { [ordered]@{ status = "$($s.Status)"; startType = "$($s.StartType)" } } else { [ordered]@{ present = $false } }
    }
    $d.claudeEnvironments = @(Invoke-InvProbe 'claudeEnvironments' {
            Get-ChildItem -LiteralPath $root -Force -Filter '.claude*' -ErrorAction SilentlyContinue | ForEach-Object {
                $e = [ordered]@{ name = $_.Name; kind = if ($_.PSIsContainer) { 'directory' } else { 'file' } }
                if ($_.PSIsContainer) { $e.hasCredentialsFile = Test-Path -LiteralPath (Join-Path $_.FullName '.credentials.json') }
                $e
            }
        })
    $d.gitCredentialHelpers = Invoke-InvProbe 'gitCredentialHelpers' {
        $git = @(Find-InvCommand 'git') | Select-Object -First 1
        if ($git) {
            $h = [ordered]@{}
            foreach ($scope in '--system', '--global') { $h[$scope.TrimStart('-')] = @(Get-InvLines (Invoke-InvCommand -FilePath $git -Arguments 'config', $scope, '--get-all', 'credential.helper' -TimeoutSeconds $Ctx.Timeout).stdout) }
            $h
        }
    }
    $d.microsoftAccountsSignedIn = Invoke-InvProbe 'microsoftAccounts' { @(Get-ChildItem -LiteralPath 'HKCU:\Software\Microsoft\IdentityCRL\StoredIdentities' -ErrorAction SilentlyContinue).Count }
    $d.certificatesWithPrivateKey = @(Invoke-InvProbe 'certificates' {
            Get-ChildItem -LiteralPath 'Cert:\CurrentUser\My' | Where-Object { $_.HasPrivateKey } | ForEach-Object {
                [ordered]@{ thumbprint = $_.Thumbprint; issuer = (Protect-InvText $_.Issuer); notAfter = $_.NotAfter; expired = ($_.NotAfter -lt (Get-Date)) }
            }
        })
    return $d
}

# ------------------------------------------------------------------------------------------
# Summary
# ------------------------------------------------------------------------------------------

function Get-InvCount { param($Value) if ($null -eq $Value) { return 0 } return @($Value).Count }

function New-InvSummary {
    param([Parameter(Mandatory)]$Manifest, [Parameter(Mandatory)][hashtable]$Data)
    $L = New-Object System.Collections.Generic.List[string]
    $warn = New-Object System.Collections.Generic.List[string]
    $L.Add("# Device inventory: $($Manifest.computerName)")
    $L.Add('')
    $L.Add("Collected $($Manifest.startedAt) by $($Manifest.tool) $($Manifest.toolVersion) (PowerShell $($Manifest.psVersion), elevated: $($Manifest.elevated)).")
    $L.Add('This bundle identifies this device and its user. Keep it private.')
    $L.Add('')
    $s = $Data['system']
    if ($s) {
        $L.Add('## Device')
        if ($s.os) { $L.Add("- OS: $($s.os.caption) $($s.os.displayVersion) (build $($s.os.build).$($s.os.ubr), $($s.os.architecture))") }
        if ($s.computer) { $L.Add("- Model: $($s.computer.Manufacturer) $($s.computer.Model); RAM $([Math]::Round([double]$s.computer.TotalPhysicalMemory / 1GB, 1)) GB") }
        foreach ($p in @($s.processors)) { if ($p) { $L.Add("- CPU: $($p.Name) ($($p.NumberOfCores) cores / $($p.NumberOfLogicalProcessors) threads)") } }
        if ($s.firmware) { $L.Add("- Firmware: $($s.firmware.type); Secure Boot: $($s.firmware.secureBoot)") }
        $L.Add('')
    }
    $h = $Data['hardware']
    if ($h -and (Get-InvCount $h.problemDevices)) {
        $warn.Add("$(Get-InvCount $h.problemDevices) device(s) report a problem (see hardware.json problemDevices).")
    }
    $st = $Data['storage']
    if ($st) {
        $L.Add('## Storage')
        foreach ($v in @($st.volumes)) {
            if (-not $v) { continue }
            $size = if ($v.size) { '{0:N0} GB, {1}% free' -f ($v.size / 1GB), $v.freePercent } else { 'no media' }
            $bl = if ($v.Contains('bitLocker') -and $v.bitLocker) { ", BitLocker $($v.bitLocker.state)" } else { '' }
            $L.Add("- $($v.drive) $($v.type) $($v.fileSystem) '$($v.label)': $size$bl")
            if ($v.type -eq 'fixed' -and $v.Contains('freePercent') -and $v.freePercent -lt 10) { $warn.Add("Volume $($v.drive) has less than 10% free space.") }
        }
        foreach ($r in @($st.rootFolders)) {
            if (-not $r) { continue }
            $custom = @($r.folders | Where-Object { -not $_.standard -and -not $_.hidden } | ForEach-Object { $_.name })
            if ($custom.Count) { $L.Add("- Non-standard folders on $($r.drive)\: $($custom -join ', ')") }
        }
        $L.Add('')
    }
    $u = $Data['userprofile']
    if ($u) {
        $redirected = @($u.knownFolders | Where-Object { $_ -and $_.redirected } | ForEach-Object { "$($_.name) -> $($_.path)" })
        if ($redirected.Count) { $L.Add('## Redirected known folders'); foreach ($r in $redirected) { $L.Add("- $r") }; $L.Add('') }
    }
    $sy = $Data['sync']
    if ($sy) { $L.Add('## Sync clients'); if (Get-InvCount $sy.clients) { foreach ($c in @($sy.clients)) { $L.Add("- $($c.name)$(if ($c.running) { ' (running)' })") } } else { $L.Add('- none detected') }; $L.Add('') }
    $a = $Data['applications']
    if ($a) { $L.Add('## Software'); $L.Add("- Installed programs: $(Get-InvCount $a.installed); Store packages: $(Get-InvCount $a.storePackages)") }
    $dt = $Data['devtools']
    if ($dt) {
        $found = @($dt.tools | Where-Object { $_ -and $_.found })
        if (-not $a) { $L.Add('## Software') }
        $L.Add("- Developer tools on PATH: $(@($found | ForEach-Object { $_.name }) -join ', ')")
        foreach ($t in @($found | Where-Object { @($_.paths).Count -gt 1 })) { $L.Add("- '$($t.name)' found $(@($t.paths).Count) times on PATH; first wins: $($t.paths[0])") }
    }
    if ($a -or $dt) { $L.Add('') }
    $c = $Data['credentials']
    if ($c) {
        $L.Add('## Credential stores (presence only)')
        $L.Add("- Credential Manager entries: $(Get-InvCount $c.credentialManager)")
        $L.Add("- Credential files/folders: $(@($c.files | Where-Object { $_ } | ForEach-Object { $_.path }) -join ', ')")
        foreach ($f in @($c.files | Where-Object { $_ -and $_.plaintextSecretsLikely })) { $warn.Add("$($f.path) may hold plaintext secrets: include it in credential recovery planning, never in plain backups.") }
        $L.Add('')
    }
    if (-not $Manifest.elevated) { $warn.Add('Not elevated: TPM, capabilities, BitLocker protectors were not inspected. Re-run as administrator for those.') }
    foreach ($sec in @($Manifest.sections)) { if ($sec.status -ne 'ok') { $warn.Add("Section '$($sec.name)' is $($sec.status) ($(@($sec.issues).Count) issue(s), see manifest.json).") } }
    $L.Add('## Attention')
    if ($warn.Count) { foreach ($w in $warn) { $L.Add("- $w") } } else { $L.Add('- nothing flagged') }
    $L.Add('')
    $L.Add('## Sections')
    $L.Add('| Section | Status | Time | Issues |')
    $L.Add('|---|---|---|---|')
    foreach ($sec in @($Manifest.sections)) { $L.Add("| $($sec.name) | $($sec.status) | $([Math]::Round($sec.durationMs / 1000.0, 1)) s | $(@($sec.issues).Count) |") }
    return ($L -join "`r`n") + "`r`n"
}

# ------------------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------------------

# Dot-sourcing (tests) loads the functions only.
if ($MyInvocation.InvocationName -eq '.') { return }

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'Inventory.ps1 supports Windows only.' }
if (-not $OutputPath) { $OutputPath = [System.IO.Path]::Combine($env:LOCALAPPDATA, 'DeviceGuider', 'inventory') }
$Section = @($Section | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
if (-not $Section.Count) { $Section = $InventorySections }
$unknown = @($Section | Where-Object { $_ -notin $InventorySections })
if ($unknown.Count) { throw "Unknown section(s): $($unknown -join ', '). Valid: $($InventorySections -join ', ')." }
$OutputPath = [System.IO.Path]::GetFullPath($OutputPath)

$started = Get-Date
$bundle = Join-Path $OutputPath ('inventory-{0}-{1}' -f $env:COMPUTERNAME, $started.ToString('yyyyMMdd-HHmmss'))
if (Test-Path -LiteralPath $bundle) { throw "Bundle folder already exists: $bundle" }
New-Item -ItemType Directory -Path $bundle -Force | Out-Null

$ctx = @{
    Bundle = $bundle; Elevated = (Test-InvElevated); ProfileRoot = $ProfileRoot.TrimEnd('\'); Timeout = $CommandTimeoutSeconds
    Measure = [bool]$MeasureFolders; MeasureTimeout = $MeasureTimeoutSeconds; Winget = [bool]$Winget; ExtraTools = @($ExtraTools)
}
$collectors = @{
    system = { Get-InvSystem $ctx }; hardware = { Get-InvHardware $ctx }; drivers = { Get-InvDrivers $ctx }; windows = { Get-InvWindows $ctx }
    applications = { Get-InvApplications $ctx }; devtools = { Get-InvDevTools $ctx }; storage = { Get-InvStorage $ctx }
    userprofile = { Get-InvUserProfile $ctx }; sync = { Get-InvSync $ctx }; credentials = { Get-InvCredentials $ctx }
}

Write-Host "DeviceGuider inventory -> $bundle"
$data = @{}
$records = New-Object System.Collections.ArrayList
foreach ($name in $InventorySections) {
    if ($name -notin $Section) { continue }
    Write-Host ('  {0,-13}' -f $name) -NoNewline
    $r = Invoke-InvSection -Name $name -Collector $collectors[$name]
    $data[$name] = ConvertTo-InvData $r.Data
    $file = "$name.json"
    $path = Join-Path $bundle $file
    Write-InvJson -Path $path -InputObject ([ordered]@{ section = $name; schemaVersion = $InventorySchemaVersion; collectedAt = (Get-Date); data = $data[$name] })
    [void]$records.Add([ordered]@{ name = $name; status = $r.Status; durationMs = $r.DurationMs; file = $file; sha256 = (Get-InvFileHash $path); issues = $r.Issues })
    $color = switch ($r.Status) { 'ok' { 'Green' } 'partial' { 'Yellow' } default { 'Red' } }
    Write-Host ('{0,-8} {1,6:N1} s' -f $r.Status, ($r.DurationMs / 1000.0)) -ForegroundColor $color
}

$manifest = [ordered]@{
    schemaVersion = $InventorySchemaVersion; tool = 'DeviceGuider inventory'; toolVersion = $InventoryToolVersion
    scriptSha256 = (Get-InvFileHash $PSCommandPath)
    computerName = $env:COMPUTERNAME; userName = $env:USERNAME; elevated = $ctx.Elevated
    psVersion = $PSVersionTable.PSVersion.ToString(); psEdition = $PSVersionTable.PSEdition
    startedAt = $started.ToString('o'); finishedAt = (Get-Date).ToString('o')
    options = [ordered]@{ sections = @($Section); winget = $ctx.Winget; measureFolders = $ctx.Measure; extraTools = $ctx.ExtraTools; commandTimeoutSeconds = $CommandTimeoutSeconds; measureTimeoutSeconds = $MeasureTimeoutSeconds; profileRoot = $ctx.ProfileRoot }
    sections = $records.ToArray()
}
Write-InvJson -Path (Join-Path $bundle 'manifest.json') -InputObject $manifest
Write-InvText -Path (Join-Path $bundle 'summary.md') -Text (New-InvSummary -Manifest (ConvertTo-InvData $manifest) -Data $data)

$zipPath = $null
if ($Zip) {
    $zipPath = "$bundle.zip"
    Compress-Archive -Path (Join-Path $bundle '*') -DestinationPath $zipPath
}
Write-Host "Done in $([Math]::Round(((Get-Date) - $started).TotalSeconds, 1)) s. Summary: $(Join-Path $bundle 'summary.md')"
[pscustomobject]@{ Bundle = $bundle; Zip = $zipPath; Sections = @($records | ForEach-Object { [pscustomobject]@{ Name = $_.name; Status = $_.status; Issues = @($_.issues).Count } }) }
