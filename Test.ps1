#Requires -Version 7.2
<#
.SYNOPSIS
    Runs the DeviceGuider test suite (Pester 5). Tests run in isolated sandboxes under %TEMP%
    with a compiled mock claude.exe; they never touch real Claude environments or profiles.
.EXAMPLE
    .\Test.ps1
    .\Test.ps1 -Path tests\Claude.Launcher.Tests.ps1 -Output Detailed
#>
param([string[]]$Path = (Join-Path $PSScriptRoot 'tests'), [ValidateSet('None', 'Normal', 'Detailed', 'Diagnostic')][string]$Output = 'Normal')
$ErrorActionPreference = 'Stop'
$pester = Get-Module -ListAvailable Pester | Where-Object Version -ge '5.5.0' | Sort-Object Version -Descending | Select-Object -First 1
if (-not $pester) { throw 'Pester 5.5+ is required: Install-Module Pester -Scope CurrentUser -MinimumVersion 5.5.0' }
Import-Module $pester -Force
$config = New-PesterConfiguration
$config.Run.Path = $Path
$config.Run.PassThru = $true
$config.Output.Verbosity = $Output
$result = Invoke-Pester -Configuration $config
exit $result.FailedCount
