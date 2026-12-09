<#
.SYNOPSIS
    Writes an autounattend.xml for a Windows 11 install USB, so the first account is a local account
    with the name you choose (and so its profile folder: C:\Users\<UserName>).

.DESCRIPTION
    Windows names the profile folder when the account is first created. Signing in with a Microsoft
    account during setup gives it a name taken from the email address, and the folder can't be
    renamed safely afterwards. With this answer file, setup instead:
      * creates a local administrator account named -UserName, without a password, and signs it in
        once automatically;
      * skips the Microsoft account and local account screens (OOBE), and the licence page;
      * optionally names the computer (-ComputerName).
    Everything else stays interactive: language, edition, and above all which disk and partitions to
    install on, so a data drive is never touched by the answer file.

    After setup, link your Microsoft account (Settings > Accounts > Your info > Sign in with a
    Microsoft account instead). The profile folder keeps its name. Until then the account has no
    password: link it, or set one, straight away.

    Windows Setup reads autounattend.xml from the root of any removable drive, so put it next to
    setup.exe on the install USB (-OutputPath E:\). Remove it afterwards: it would apply to any later
    install from that stick.

    Standalone (no DeviceGuider modules), Windows PowerShell 5.1 or PowerShell 7, ASCII only.

.EXAMPLE
    .\New-SetupAnswerFile.ps1 -UserName Me -ComputerName HOME-DESKTOP -OutputPath E:\
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$UserName,
    [string]$ComputerName,
    # A folder (the USB stick's root) or a full file path.
    [Parameter(Mandatory)][string]$OutputPath,
    [ValidateSet('amd64', 'arm64')][string]$Architecture = 'amd64',
    # Overwrite an existing autounattend.xml.
    [switch]$Force
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# Local account names: up to 20 characters, none of " / \ [ ] : ; | = , + * ? < > @, not only dots or spaces.
if ($UserName.Length -gt 20 -or $UserName -match '["/\\\[\]:;|=,+*?<>@]' -or $UserName -match '^[\s.]*$') {
    throw "'$UserName' is not a valid local account name (up to 20 characters, none of `" / \ [ ] : ; | = , + * ? < > @)."
}
if ($UserName -in 'Administrator', 'Guest', 'DefaultAccount', 'WDAGUtilityAccount') { throw "'$UserName' is a built-in account name." }
if ($ComputerName -and ($ComputerName.Length -gt 15 -or $ComputerName -notmatch '^[A-Za-z0-9-]+$' -or $ComputerName -match '^\d+$')) {
    throw "'$ComputerName' is not a valid computer name (up to 15 letters, digits or '-', not only digits)."
}

$path = $OutputPath
if ((Test-Path -LiteralPath $path -PathType Container) -or $path.EndsWith('\') -or $path.EndsWith('/')) { $path = Join-Path $path 'autounattend.xml' }
$path = [System.IO.Path]::GetFullPath($path)
if ((Test-Path -LiteralPath $path) -and -not $Force) { throw "$path already exists. Pass -Force to replace it." }

function ConvertTo-XmlText([string]$Text) { [System.Security.SecurityElement]::Escape($Text) }

$component = "name=`"Microsoft-Windows-Shell-Setup`" processorArchitecture=`"$Architecture`" publicKeyToken=`"31bf3856ad364e35`" language=`"neutral`" versionScope=`"nonSxS`""
$user = ConvertTo-XmlText $UserName
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add('<?xml version="1.0" encoding="utf-8"?>')
$lines.Add('<!-- Written by DeviceGuider tools\New-SetupAnswerFile.ps1. Creates a local account so the profile folder gets the chosen name. Disk selection stays interactive. -->')
$lines.Add('<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">')
if ($ComputerName) {
    $lines.Add('  <settings pass="specialize">')
    $lines.Add("    <component $component>")
    $lines.Add("      <ComputerName>$(ConvertTo-XmlText $ComputerName)</ComputerName>")
    $lines.Add('    </component>')
    $lines.Add('  </settings>')
}
$lines.Add('  <settings pass="oobeSystem">')
$lines.Add("    <component $component>")
$lines.Add('      <OOBE>')
$lines.Add('        <HideEULAPage>true</HideEULAPage>')
$lines.Add('        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>')
$lines.Add('        <HideLocalAccountScreen>true</HideLocalAccountScreen>')
$lines.Add('      </OOBE>')
$lines.Add('      <UserAccounts>')
$lines.Add('        <LocalAccounts>')
$lines.Add('          <LocalAccount wcm:action="add">')
$lines.Add("            <Name>$user</Name>")
$lines.Add("            <DisplayName>$user</DisplayName>")
$lines.Add('            <Group>Administrators</Group>')
$lines.Add('            <Password><Value></Value><PlainText>true</PlainText></Password>')
$lines.Add('          </LocalAccount>')
$lines.Add('        </LocalAccounts>')
$lines.Add('      </UserAccounts>')
$lines.Add('      <AutoLogon>')
$lines.Add("        <Username>$user</Username>")
$lines.Add('        <Enabled>true</Enabled>')
$lines.Add('        <LogonCount>1</LogonCount>')
$lines.Add('        <Password><Value></Value><PlainText>true</PlainText></Password>')
$lines.Add('      </AutoLogon>')
$lines.Add('    </component>')
$lines.Add('  </settings>')
$lines.Add('</unattend>')
$xml = ($lines -join "`r`n") + "`r`n"
[void][xml]$xml   # well-formed, or throw before writing anything

if (-not $PSCmdlet.ShouldProcess($path, "Write a Windows setup answer file (local account '$UserName'$(if ($ComputerName) { ", computer $ComputerName" }))")) { return }
$dir = Split-Path -Parent $path
if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
[System.IO.File]::WriteAllText($path, $xml, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Wrote $path" -ForegroundColor Green
Write-Host "  Boot the target device from this USB. Setup will ask for language, edition and the disk (choose carefully), then"
Write-Host "  create the local account '$UserName' (profile folder C:\Users\$UserName) and sign it in."
Write-Host "  Then link your Microsoft account: Settings > Accounts > Your info > Sign in with a Microsoft account instead."
Write-Host "  Delete $path from the stick afterwards."
$path
