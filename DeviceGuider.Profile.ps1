# DeviceGuider session loader. Dot-sourced by the PowerShell profile block from the
# installed runtime (%LOCALAPPDATA%\DeviceGuider\runtime). Never fails the profile.
try {
    $dgModules = Join-Path $PSScriptRoot 'modules'
    foreach ($dgName in 'DeviceGuider.Core', 'DeviceGuider.Workspaces', 'DeviceGuider.Claude') {
        Import-Module (Join-Path $dgModules "$dgName\$dgName.psm1") -Global -DisableNameChecking -ErrorAction Stop
    }
    Initialize-DGWorkspaceCommands
    Initialize-DGClaudeCommands
}
catch {
    Write-Warning "DeviceGuider failed to load: $($_.Exception.Message). Run Install.ps1 from your DeviceGuider checkout, or start pwsh -NoProfile to bypass."
}
finally {
    Remove-Variable -Name dgModules, dgName -ErrorAction SilentlyContinue
}
