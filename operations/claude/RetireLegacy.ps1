#Requires -Version 7.2
<#
.SYNOPSIS
    Retires the legacy, unqualified Claude Code environment (~/.claude, ~/.claude.json[.backup]).
    Never run automatically. Every action is explicit; nothing here modifies the Claude executable.

.DESCRIPTION
    Audit    Read-only report: legacy paths, running Claude processes, gate state, archives.
             -IncludeAuthStatus additionally runs 'claude auth status' against the legacy
             environment (may refresh its token; otherwise read-only).
    Archive  Copies legacy state into %LOCALAPPDATA%\DeviceGuider\archives\claude-legacy-<time>
             with a SHA-256 manifest. Sensitive: contains credentials and session history.
    Gate     Defines a PowerShell 'claude' function that refuses unqualified use (claude-<ws>
             launchers are unaffected). Not a security boundary: other programs and
             'claude.exe' typed explicitly still reach the real executable.
    Ungate   Removes the gate.
    Purge    Deletes the live legacy state. Requires: gate enabled, a verified archive that
             covers every current legacy file byte-for-byte, no running Claude processes
             (or -IgnoreRunningProcesses), and typing PURGE.
    Restore  Copies an archive back to the legacy locations (never overwrites).

.EXAMPLE
    .\RetireLegacy.ps1 -Action Audit
    .\RetireLegacy.ps1 -Action Archive
    .\RetireLegacy.ps1 -Action Gate
    .\RetireLegacy.ps1 -Action Purge -Archive "$env:LOCALAPPDATA\DeviceGuider\archives\claude-legacy-20261203-101500"
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)][ValidateSet('Audit', 'Archive', 'Gate', 'Ungate', 'Purge', 'Restore')][string]$Action,
    [string]$Archive,
    [switch]$IncludeAuthStatus,
    [switch]$IgnoreRunningProcesses,
    [string]$Confirmation
)
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$modules = Join-Path $PSScriptRoot '..\..\modules'
foreach ($n in 'DeviceGuider.Core', 'DeviceGuider.Workspaces', 'DeviceGuider.Claude') {
    if (-not (Get-Module $n)) { Import-Module (Join-Path $modules "$n\$n.psm1") -Global -DisableNameChecking }
}

function Get-LatestArchive {
    $root = Get-DGClaudeArchiveRoot
    $a = Get-ChildItem -LiteralPath $root -Directory -Filter 'claude-legacy-*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $a) { throw "No archive found in $root. Run -Action Archive first, or pass -Archive." }
    return $a.FullName
}

switch ($Action) {
    'Audit' {
        $a = Get-DGClaudeLegacyAudit -IncludeAuthStatus:$IncludeAuthStatus
        Write-Host 'Legacy Claude environment audit' -ForegroundColor White
        foreach ($p in $a.Paths) {
            if ($p.Exists) { Write-Host ('  present  {0}  ({1}, {2} files, {3:N1} MB, last write {4})' -f $p.Path, $p.Kind, $p.Files, ($p.Bytes / 1MB), $p.LastWrite) -ForegroundColor Yellow }
            else { Write-Host "  absent   $($p.Path)" -ForegroundColor DarkGray }
        }
        Write-Host "  gate     $(if ($a.Gate.Enabled) { "enabled since $($a.Gate.ChangedAt)" } else { 'disabled' })"
        Write-Host "  session  CLAUDE_CONFIG_DIR=$(if ($a.SessionConfigDir) { $a.SessionConfigDir } else { '(unset: unqualified claude here uses the legacy environment)' })"
        if ($a.Processes) {
            Write-Host "  $(@($a.Processes).Count) running Claude process(es) - their configuration directory cannot be determined externally; any may use the legacy environment:" -ForegroundColor Yellow
            foreach ($p in $a.Processes) { Write-Host ('    PID {0,-7} started {1}{2}' -f $p.ProcessId, $p.Started, $(if ($p.AncestorOfThisShell) { '  (hosts this shell)' })) }
        }
        else { Write-Host '  no running Claude processes' -ForegroundColor Green }
        foreach ($x in $a.Archives) { Write-Host "  archive  $($x.Path) [$($x.Status)$(if ($x.Purged) { ", purged $($x.Purged)" })]" }
        if ($a.AuthStatus) { Write-Host '  auth status:'; $a.AuthStatus | Format-List | Out-String | Write-Host }
        Write-Host ''
        Write-Host 'Legacy settings to consider provisioning deliberately (not copied automatically): see docs/ClaudeEnvironments.md.' -ForegroundColor DarkGray
        return $a
    }
    'Archive' { return New-DGClaudeLegacyArchive }
    'Gate' { $g = Enable-DGClaudeLegacyGate; Write-Host 'Unqualified claude is now gated in PowerShell sessions that load DeviceGuider.' -ForegroundColor Green; return $g }
    'Ungate' { $g = Disable-DGClaudeLegacyGate; Write-Host 'Gate removed. Open shells defined before this keep their function until restarted.' -ForegroundColor Green; return $g }
    'Purge' {
        if (-not $Archive) { $Archive = Get-LatestArchive; Write-Host "Using latest archive: $Archive" }
        $params = @{ Archive = $Archive; IgnoreRunningProcesses = $IgnoreRunningProcesses }
        if ($Confirmation) { $params.Confirmation = $Confirmation }
        return Remove-DGClaudeLegacyState @params -Confirm:$false
    }
    'Restore' {
        if (-not $Archive) { throw '-Archive is required for Restore.' }
        return Restore-DGClaudeLegacyArchive -Archive $Archive
    }
}
