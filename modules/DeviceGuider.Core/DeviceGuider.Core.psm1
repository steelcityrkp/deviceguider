#Requires -Version 7.2
<#
    DeviceGuider.Core
    Shared primitives: install/config locations, JSON I/O, the device profile,
    link-aware path containment, and the diagnostics registry that other
    DeviceGuider modules contribute status and doctor checks to.
#>
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$script:DGVersion = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\VERSION') -TotalCount 1 -ErrorAction SilentlyContinue) ?? '0.0.0'
$script:DGProviders = [System.Collections.Generic.List[object]]::new()

#region Locations

function Get-DGInstallRoot {
    <# Machine-local DeviceGuider home. DG_HOME overrides (used by tests and alternate installs). #>
    [CmdletBinding()] param()
    if ($env:DG_HOME) { return [System.IO.Path]::GetFullPath($env:DG_HOME) }
    if (-not $env:LOCALAPPDATA) { throw 'LOCALAPPDATA is not set; cannot determine the DeviceGuider install root. Set DG_HOME explicitly.' }
    return (Join-Path $env:LOCALAPPDATA 'DeviceGuider')
}

function Get-DGRuntimeRoot {
    <# The directory the loaded modules came from (installed runtime, or a source checkout when run from source). #>
    [CmdletBinding()] param()
    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
}

function Get-DGConfigRoot {
    <# Portable desired-state definitions. DG_CONFIG_ROOT overrides. #>
    [CmdletBinding()] param()
    if ($env:DG_CONFIG_ROOT) { return [System.IO.Path]::GetFullPath($env:DG_CONFIG_ROOT) }
    return (Join-Path (Get-DGRuntimeRoot) 'config')
}

function Get-DGVersion { [CmdletBinding()] param() $script:DGVersion }

#endregion

#region JSON and paths

function Read-DGJson {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [string]$Description = 'JSON file')
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "$Description not found: $Path"
    }
    try {
        return (Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json -Depth 32)
    }
    catch {
        throw "$Description is not valid JSON ($Path): $($_.Exception.Message)"
    }
}

function Write-DGJson {
    <# Atomic write: temp file in the same directory, then replace. UTF-8 without BOM. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$InputObject)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = $InputObject | ConvertTo-Json -Depth 32
    $tmp = "$Path.tmp-$PID"
    [System.IO.File]::WriteAllText($tmp, $json + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Expand-DGPath {
    <# Expands a leading ~ to the user's home and %VAR%/$env style variables; returns a full path. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $p = [Environment]::ExpandEnvironmentVariables($Path)
    if ($p -eq '~' -or $p -match '^~[\\/]') {
        $p = Join-Path $HOME $p.Substring([Math]::Min(2, $p.Length))
    }
    $full = [System.IO.Path]::GetFullPath($p)
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\', '/') }
    return $full
}

function Resolve-DGRealPath {
    <#
        Resolves symbolic links and junctions in every segment of an existing path,
        returning the physical location. Non-existing trailing segments are kept verbatim.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    $root = [System.IO.Path]::GetPathRoot($full)
    $segments = $full.Substring($root.Length).Split([char[]]@('\', '/'), [System.StringSplitOptions]::RemoveEmptyEntries)
    $current = $root
    $hops = 0
    $queue = [System.Collections.Generic.Queue[string]]::new([string[]]$segments)
    while ($queue.Count -gt 0) {
        $seg = $queue.Dequeue()
        $next = Join-Path $current $seg
        $item = Get-Item -LiteralPath $next -Force -ErrorAction SilentlyContinue
        if ($null -eq $item) {
            # Remaining path does not exist; append verbatim.
            $rest = @($seg) + @($queue.ToArray())
            return [System.IO.Path]::GetFullPath((Join-Path $current ($rest -join '\')))
        }
        if ($item.LinkType -and $item.Target) {
            if (++$hops -gt 40) { throw "Too many link hops while resolving '$Path'." }
            $target = @($item.Target)[0]
            if (-not [System.IO.Path]::IsPathRooted($target)) { $target = Join-Path $current $target }
            $target = [System.IO.Path]::GetFullPath($target)
            # Re-walk the target from its root so that links inside the target are also resolved.
            $troot = [System.IO.Path]::GetPathRoot($target)
            $tsegs = $target.Substring($troot.Length).Split([char[]]@('\', '/'), [System.StringSplitOptions]::RemoveEmptyEntries)
            $remaining = $queue.ToArray()
            $queue = [System.Collections.Generic.Queue[string]]::new([string[]](@($tsegs) + @($remaining)))
            $current = $troot
            continue
        }
        $current = $next
    }
    return $current
}

function Test-DGPathWithin {
    <# True when Path equals Root or lies beneath it (case-insensitive, segment-boundary aware). #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Root)
    $p = [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $r = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    if ($p.Equals($r, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $p.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Test-DGSamePath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$A, [Parameter(Mandatory)][string]$B)
    $x = [System.IO.Path]::GetFullPath($A).TrimEnd('\', '/')
    $y = [System.IO.Path]::GetFullPath($B).TrimEnd('\', '/')
    return $x.Equals($y, [StringComparison]::OrdinalIgnoreCase)
}

#endregion

function Get-DGLastExitCode {
    <# $global:LASTEXITCODE without tripping StrictMode when no native command has run yet. #>
    [CmdletBinding()] param()
    $v = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    if ($v) { return $v.Value }
    return $null
}

function Set-DGLastExitCode {
    [CmdletBinding()] param($Value)
    if ($null -eq $Value) { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue }
    else { $global:LASTEXITCODE = $Value }
}

#region Process environment

function Invoke-DGWithEnvironment {
    <#
        Runs ScriptBlock with process environment variables temporarily set (value) or
        removed ($null), restoring the exact previous state afterwards - including on
        errors and Ctrl+C.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Variables, [Parameter(Mandatory)][scriptblock]$ScriptBlock)
    $saved = @{}
    foreach ($k in $Variables.Keys) {
        $saved[$k] = if (Test-Path -LiteralPath "Env:$k") { (Get-Item -LiteralPath "Env:$k").Value } else { $null }
    }
    try {
        foreach ($k in $Variables.Keys) { Set-DGEnvironmentVariable -Name $k -Value $Variables[$k] }
        & $ScriptBlock
    }
    finally {
        foreach ($k in $saved.Keys) { Set-DGEnvironmentVariable -Name $k -Value $saved[$k] }
    }
}

function Set-DGEnvironmentVariable {
    <#
        Sets a process environment variable, or removes it when Value is $null.
        (PowerShell turns $null into "" for .NET string arguments, and current .NET keeps
        empty-valued variables, so [Environment]::SetEnvironmentVariable cannot unset reliably.)
    #>
    param([Parameter(Mandatory)][string]$Name, [AllowNull()]$Value)   # untyped on purpose: [string] would turn $null into ''
    if ($null -eq $Value) { Remove-Item -LiteralPath "Env:$Name" -ErrorAction SilentlyContinue }
    else { Set-Item -LiteralPath "Env:$Name" -Value ([string]$Value) }
}

#endregion

#region Device profile

function Get-DGDevicePath { [CmdletBinding()] param() Join-Path (Get-DGInstallRoot) 'device.json' }

function Get-DGDevice {
    <# Reads and validates the machine-local device profile. Throws an actionable error when missing/invalid. #>
    [CmdletBinding()] param()
    $path = Get-DGDevicePath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "DeviceGuider device profile not found at '$path'. Run Install.ps1 -ConfigPath <your config folder> -WorkspaceRoot <path> from your DeviceGuider checkout."
    }
    $device = Read-DGJson -Path $path -Description 'Device profile'
    if (-not (($null -ne $device.PSObject.Properties['workspaceRoot'])) -or [string]::IsNullOrWhiteSpace($device.workspaceRoot)) {
        throw "Device profile '$path' has no workspaceRoot. Re-run Install.ps1 -WorkspaceRoot <path>."
    }
    if (-not [System.IO.Path]::IsPathRooted([string]$device.workspaceRoot)) {
        throw "Device profile '$path' has a relative workspaceRoot '$($device.workspaceRoot)'; it must be absolute."
    }
    return $device
}

function Get-DGDeviceSetting {
    <# Reads an optional dotted setting (e.g. 'providers.claude.executable') from the device profile. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, $Device = (Get-DGDevice))
    $node = $Device
    foreach ($part in $Name.Split('.')) {
        if ($null -eq $node -or -not (($null -ne $node.PSObject.Properties[$part]))) { return $null }
        $node = $node.$part
    }
    return $node
}

function Get-DGStatePath {
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Name)
    Join-Path (Join-Path (Get-DGInstallRoot) 'state') $Name
}

#endregion

#region Diagnostics registry

function Register-DGProvider {
    <#
        Lets a module contribute to dg-status and dg-doctor.
        Status: scriptblock returning an ordered dictionary/object of facts.
        Doctor: scriptblock returning check objects (New-DGCheck).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [scriptblock]$Status, [scriptblock]$Doctor, [int]$Order = 100)
    $existing = $script:DGProviders | Where-Object Name -eq $Name
    foreach ($e in @($existing)) { [void]$script:DGProviders.Remove($e) }
    $script:DGProviders.Add([pscustomobject]@{ Name = $Name; Status = $Status; Doctor = $Doctor; Order = $Order })
}

function Get-DGProvider { [CmdletBinding()] param() $script:DGProviders | Sort-Object Order, Name }

function New-DGCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Area,
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][ValidateSet('OK', 'INFO', 'WARN', 'FAIL')][string]$Status,
        [string]$Detail = '',
        [string]$Remedy = ''
    )
    [pscustomobject]@{ PSTypeName = 'DeviceGuider.Check'; Area = $Area; Check = $Check; Status = $Status; Detail = $Detail; Remedy = $Remedy }
}

function Write-DGCheckReport {
    <# Renders check objects to the host (not the output stream). Returns nothing. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Checks, [string]$Title = 'DeviceGuider')
    $colors = @{ OK = 'Green'; INFO = 'Cyan'; WARN = 'Yellow'; FAIL = 'Red' }
    Write-Host $Title -ForegroundColor White
    $area = $null
    foreach ($c in $Checks) {
        if ($c.Area -ne $area) { $area = $c.Area; Write-Host ''; Write-Host "  [$area]" -ForegroundColor White }
        Write-Host ('    {0,-4} ' -f $c.Status) -ForegroundColor $colors[$c.Status] -NoNewline
        Write-Host $c.Check -NoNewline
        if ($c.Detail) { Write-Host " - $($c.Detail)" -ForegroundColor Gray } else { Write-Host '' }
        if ($c.Remedy -and $c.Status -in 'WARN', 'FAIL') { Write-Host "         -> $($c.Remedy)" -ForegroundColor DarkYellow }
    }
    $fail = @($Checks | Where-Object Status -eq 'FAIL').Count
    $warn = @($Checks | Where-Object Status -eq 'WARN').Count
    Write-Host ''
    $summaryColor = if ($fail) { 'Red' } elseif ($warn) { 'Yellow' } else { 'Green' }
    Write-Host ("  {0} checks: {1} failed, {2} warnings" -f $Checks.Count, $fail, $warn) -ForegroundColor $summaryColor
}

function Get-DGStatus {
    <# dg-status: concise device and runtime summary. #>
    [CmdletBinding()] param()
    $installRoot = Get-DGInstallRoot
    $facts = [ordered]@{
        Version      = Get-DGVersion
        Device       = $env:COMPUTERNAME
        InstallRoot  = $installRoot
        RuntimeRoot  = Get-DGRuntimeRoot
        ConfigRoot   = Get-DGConfigRoot
    }
    try {
        $device = Get-DGDevice
        $facts.WorkspaceRoot = $device.workspaceRoot
        $facts.SourcePath = Get-DGDeviceSetting -Name 'sourcePath' -Device $device
        $facts.ConfigPath = Get-DGDeviceSetting -Name 'configPath' -Device $device
        $facts.InstalledAt = Get-DGDeviceSetting -Name 'installedAt' -Device $device
        $facts.ProfilePath = Get-DGDeviceSetting -Name 'profilePath' -Device $device
    }
    catch { $facts.DeviceProfile = "ERROR: $($_.Exception.Message)" }
    foreach ($p in Get-DGProvider) {
        if (-not $p.Status) { continue }
        try {
            $r = & $p.Status
            if ($r -is [System.Collections.IDictionary]) { foreach ($k in $r.Keys) { $facts[$k] = $r[$k] } }
        }
        catch { $facts["$($p.Name)Status"] = "ERROR: $($_.Exception.Message)" }
    }
    [pscustomobject]$facts
}

function Test-DGInstallation {
    <# Core checks for the runtime and device profile. #>
    [CmdletBinding()] param()
    $area = 'Runtime'
    if ($PSVersionTable.PSVersion -ge [version]'7.2') { New-DGCheck $area 'PowerShell version' OK "$($PSVersionTable.PSVersion)" }
    else { New-DGCheck $area 'PowerShell version' FAIL "$($PSVersionTable.PSVersion)" 'Install PowerShell 7.2 or later.' }

    $installRoot = Get-DGInstallRoot
    $runtimeRoot = Get-DGRuntimeRoot
    $manifestPath = Join-Path $runtimeRoot 'manifest.json'
    if (Test-Path -LiteralPath $manifestPath) {
        $manifest = Read-DGJson -Path $manifestPath -Description 'Runtime manifest'
        $configCommit = if ($null -ne $manifest.PSObject.Properties['configCommit']) { ", config $($manifest.configCommit)" } else { '' }
        New-DGCheck $area 'Runtime manifest' OK "v$($manifest.version) installed $($manifest.installedAt) from engine $($manifest.sourceCommit)$configCommit"
        $bad = foreach ($f in $manifest.files) {
            $fp = Join-Path $runtimeRoot $f.path
            if (-not (Test-Path -LiteralPath $fp) -or (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash -ne $f.sha256) { $f.path }
        }
        if ($bad) { New-DGCheck $area 'Runtime integrity' FAIL "Modified or missing: $(@($bad) -join ', ')" 'Re-run Install.ps1 from the source repository.' }
        else { New-DGCheck $area 'Runtime integrity' OK "$(@($manifest.files).Count) files verified" }

        # Drift: compare each installed file with where it came from (engine repo or configuration folder).
        $layers = @(if ($null -ne $manifest.PSObject.Properties['layers']) { $manifest.layers | Where-Object { $null -ne $_ } })
        foreach ($l in $layers) { New-DGCheck $area "Configuration layer $($l.name)" INFO "$(@($l.workspaces) -join ', ') from $($l.path)$(if ($l.commit) { " ($($l.commit))" })" }
        $roots = @($manifest.sourcePath) + @(if ($null -ne $manifest.PSObject.Properties['configPath']) { $manifest.configPath }) + @($layers | ForEach-Object { $_.path })
        if (@($roots | Where-Object { $_ -and (Test-Path -LiteralPath $_) }).Count -eq @($roots).Count) {
            $drift = foreach ($f in $manifest.files) {
                if ($null -ne $f.PSObject.Properties['inputs']) {
                    # Composed from a configuration layer and your own definition: compare each input.
                    foreach ($in in @($f.inputs)) { if (-not (Test-Path -LiteralPath $in.path) -or (Get-FileHash -LiteralPath $in.path -Algorithm SHA256).Hash -ne $in.sha256) { $f.path; break } }
                    continue
                }
                $sp = if ($null -ne $f.PSObject.Properties['source']) { $f.source } else { Join-Path $manifest.sourcePath $f.path }
                if (-not (Test-Path -LiteralPath $sp) -or (Get-FileHash -LiteralPath $sp -Algorithm SHA256).Hash -ne $f.sha256) { $f.path }
            }
            $added = @()
            if ($null -ne $manifest.PSObject.Properties['configPath']) {
                $known = @($manifest.files | Where-Object { $_.path -like 'config\*' } | ForEach-Object { $_.path.Substring(7) })
                $added = @(Get-ChildItem -LiteralPath $manifest.configPath -Recurse -File -Force |
                        Where-Object { $_.FullName -notmatch '[\\/]\.git([\\/]|$)' } |
                        ForEach-Object { [System.IO.Path]::GetRelativePath($manifest.configPath, $_.FullName) } |
                        Where-Object { $_ -notin $known } | ForEach-Object { "config\$_ (new)" })
            }
            $drift = @($drift) + $added
            if ($drift) { New-DGCheck $area 'Source drift' WARN "Sources differ from installed runtime: $(@($drift | Select-Object -First 5) -join ', ')$(if (@($drift).Count -gt 5) { ', ...' })" "Re-run Install.ps1 in $($manifest.sourcePath) to deploy the changes." }
            else { New-DGCheck $area 'Source drift' OK 'Installed runtime matches engine and configuration sources' }
        }
        else { New-DGCheck $area 'Source drift' INFO 'Engine or configuration repository not available on this device' }
    }
    else {
        New-DGCheck $area 'Runtime manifest' INFO "Running from source ($runtimeRoot), not an installed runtime"
    }

    try {
        $device = Get-DGDevice
        New-DGCheck 'Device' 'Device profile' OK (Get-DGDevicePath)
        if (Test-Path -LiteralPath $device.workspaceRoot -PathType Container) { New-DGCheck 'Device' 'Workspace root' OK $device.workspaceRoot }
        else { New-DGCheck 'Device' 'Workspace root' FAIL "Missing: $($device.workspaceRoot)" 'Create it or re-run Install.ps1 -WorkspaceRoot <path>.' }
        $profilePath = Get-DGDeviceSetting -Name 'profilePath' -Device $device
        if ($profilePath) {
            if ((Test-Path -LiteralPath $profilePath) -and (Select-String -LiteralPath $profilePath -SimpleMatch '# >>> DeviceGuider >>>' -Quiet)) {
                New-DGCheck 'Device' 'PowerShell profile integration' OK $profilePath
            }
            else { New-DGCheck 'Device' 'PowerShell profile integration' WARN "DeviceGuider block not found in $profilePath" 'Re-run Install.ps1.' }
        }
        else { New-DGCheck 'Device' 'PowerShell profile integration' INFO 'Profile integration was skipped at install time' }
    }
    catch { New-DGCheck 'Device' 'Device profile' FAIL $_.Exception.Message 'Run Install.ps1 -WorkspaceRoot <path>.' }
}

function Invoke-DGDoctor {
    <# dg-doctor: runs every registered diagnostic. -PassThru returns the check objects. #>
    [CmdletBinding()]
    param([switch]$PassThru, [switch]$SkipIdentity)
    $checks = [System.Collections.Generic.List[object]]::new()
    foreach ($c in Test-DGInstallation) { $checks.Add($c) }
    foreach ($p in Get-DGProvider) {
        if (-not $p.Doctor) { continue }
        try { foreach ($c in (& $p.Doctor -SkipIdentity:$SkipIdentity)) { $checks.Add($c) } }
        catch { $checks.Add((New-DGCheck $p.Name 'Diagnostics' FAIL $_.Exception.Message)) }
    }
    if ($PassThru) { return $checks.ToArray() }
    Write-DGCheckReport -Checks $checks.ToArray() -Title "DeviceGuider $(Get-DGVersion) doctor - $env:COMPUTERNAME"
}

#endregion

Set-Alias -Name dg-status -Value Get-DGStatus
Set-Alias -Name dg-doctor -Value Invoke-DGDoctor

Export-ModuleMember -Function * -Alias dg-status, dg-doctor
