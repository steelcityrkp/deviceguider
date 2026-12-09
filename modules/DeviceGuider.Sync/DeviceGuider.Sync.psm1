#Requires -Version 7.2
<#
    DeviceGuider.Sync
    Keeps a device's workspaces in step with the configuration, and so with your other devices:

      * Repositories (dg-ws-repos): each workspace definition's `repositories` are cloned when
        missing. Existing checkouts are never changed, except by -Pull (fast-forward, clean only).
      * Workspace files (dg-ws-files): files that live in a workspace but in no repository (a
        workspace's root CLAUDE.md) come from the configuration's assets. A file edited here is
        never overwritten: -Capture copies it back into the configuration checkout to commit.
      * Commit identity (dg-ws-identity): a git user.email (and name) per workspace, from the
        definition's git section (the same on every device) or set on one device, applied by folder
        through an includeIf in the global git configuration, so fresh clones commit as the right
        person.
      * dg-sync: pull the engine and configuration, test and install, then the three above.

    Discover > Plan > Apply > Verify, as everywhere: existing content is adopted, never silently
    replaced; what DeviceGuider applied is recorded in <InstallRoot>\workspaces\files.json.
#>
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Core\DeviceGuider.Core.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Workspaces\DeviceGuider.Workspaces.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Context\DeviceGuider.Context.psm1')

Update-TypeData -TypeName 'DeviceGuider.SyncResult' -DefaultDisplayPropertySet Workspace, Item, Action, Result, Detail -Force
Update-TypeData -TypeName 'DeviceGuider.WorkspaceIdentity' -DefaultDisplayPropertySet Workspace, Email, Name, State, Detail -Force

#region Helpers

function Invoke-DGGit {
    <# Runs git; returns Found, ExitCode and Output (stdout and stderr). Never throws for git failures. #>
    [CmdletBinding()] param([Parameter(Mandatory)][string[]]$Arguments)
    $git = Get-Command -Name 'git' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) { return [pscustomobject]@{ Found = $false; ExitCode = $null; Output = 'git is not installed' } }
    $saved = Get-DGLastExitCode
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $git.Source @Arguments 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    }
    finally { Set-DGLastExitCode $saved }
    [pscustomobject]@{ Found = $true; ExitCode = $code; Output = (@($out) -join "`n").Trim() }
}

function ConvertTo-DGRepositoryKey {
    <# Normalizes a remote address so https, ssh and scp-like forms of the same repository compare equal. #>
    [CmdletBinding()] param([Parameter(Mandatory)][AllowEmptyString()][string]$Url)
    $u = $Url.Trim().TrimEnd('/')
    if ($u -match '^[A-Za-z0-9._-]+@([A-Za-z0-9.-]+):(.+)$') { $u = "https://$($Matches[1])/$($Matches[2])" }
    $u = $u -replace '^(ssh|git|http|https)://([^@/]+@)?', 'https://'
    if ($u.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) { $u = $u.Substring(0, $u.Length - 4) }
    return $u.TrimEnd('/').ToLowerInvariant()
}

function Get-DGFileHash([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function New-DGSyncResult([string]$Workspace, [string]$Item, [string]$Action, [string]$Result, [string]$Detail) {
    [pscustomobject]@{ PSTypeName = 'DeviceGuider.SyncResult'; Workspace = $Workspace; Item = $Item; Action = $Action; Result = $Result; Detail = $Detail }
}

function Get-DGSourceConfigPath {
    <# The configuration checkout this device installs from (device.json configPath), or $null. #>
    [CmdletBinding()] param()
    try { $p = Get-DGDeviceSetting -Name 'configPath' } catch { return $null }
    if ($p -and (Test-Path -LiteralPath $p -PathType Container)) { return [string]$p }
    return $null
}

#endregion

#region Repositories

function Get-DGRepositoryPlan {
    <#
        Discover + Plan for each workspace's declared repositories. Actions: Present, Clone (missing
        or an empty folder), OtherRemote (a checkout of something else), NotRepository (a folder
        with content but no git), Blocked (workspace folder or git missing).
    #>
    [CmdletBinding()] param([string]$Workspace)
    $defs = @(Get-DGWorkspaceDefinition)
    $hasGit = [bool](Get-Command -Name 'git' -CommandType Application -ErrorAction SilentlyContinue)
    foreach ($w in @(Get-DGWorkspace)) {
        if ($Workspace -and $w.Id -ne $Workspace) { continue }
        $d = $defs | Where-Object Workspace -eq $w.Id
        if (-not $d -or -not @($d.Repositories).Count) { continue }
        foreach ($r in $d.Repositories) {
            $path = [System.IO.Path]::Join($w.Path, $r.Directory)
            $step = { param($a, $detail) [pscustomobject]@{ Workspace = $w.Id; Directory = $r.Directory; Url = $r.Url; Path = $path; Action = $a; Detail = $detail } }
            if (-not (Test-Path -LiteralPath $w.Path -PathType Container)) { & $step 'Blocked' "workspace folder missing: $($w.Path)"; continue }
            if (-not $hasGit) { & $step 'Blocked' 'git is not installed'; continue }
            if (-not (Test-Path -LiteralPath $path)) { & $step 'Clone' 'not on this device'; continue }
            if (Test-Path -LiteralPath (Join-Path $path '.git')) {
                $o = Invoke-DGGit @('-C', $path, 'remote', 'get-url', 'origin')
                if ($o.ExitCode -ne 0 -or -not $o.Output) { & $step 'OtherRemote' 'a checkout without an origin remote'; continue }
                if ((ConvertTo-DGRepositoryKey $o.Output) -ne (ConvertTo-DGRepositoryKey $r.Url)) { & $step 'OtherRemote' "a checkout of $($o.Output)"; continue }
                & $step 'Present' $path
                continue
            }
            if (-not (Test-Path -LiteralPath $path -PathType Container) -or @(Get-ChildItem -LiteralPath $path -Force).Count) { & $step 'NotRepository' "$path exists and is not a git checkout"; continue }
            & $step 'Clone' 'empty folder'
        }
    }
}

function Update-DGRepositoryCheckout {
    <# Fast-forwards a clean checkout that has an upstream. Returns Result and Detail; never merges or rebases. #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Path)
    $dirty = Invoke-DGGit @('-C', $Path, 'status', '--porcelain')
    if ($dirty.ExitCode -ne 0) { return [pscustomobject]@{ Result = 'Failed'; Detail = $dirty.Output } }
    if ($dirty.Output) { return [pscustomobject]@{ Result = 'Skipped'; Detail = 'local changes: not pulled' } }
    $up = Invoke-DGGit @('-C', $Path, 'rev-parse', '--abbrev-ref', '@{u}')
    if ($up.ExitCode -ne 0) { return [pscustomobject]@{ Result = 'Skipped'; Detail = 'no upstream branch' } }
    $before = (Invoke-DGGit @('-C', $Path, 'rev-parse', 'HEAD')).Output
    $pull = Invoke-DGGit @('-C', $Path, 'pull', '--ff-only', '--quiet')
    if ($pull.ExitCode -ne 0) { return [pscustomobject]@{ Result = 'Skipped'; Detail = "could not fast-forward (diverged or offline): $(($pull.Output -split "`n")[0])" } }
    $after = (Invoke-DGGit @('-C', $Path, 'rev-parse', 'HEAD')).Output
    if ($before -eq $after) { return [pscustomobject]@{ Result = 'UpToDate'; Detail = $up.Output } }
    $n = (Invoke-DGGit @('-C', $Path, 'rev-list', '--count', "$before..$after")).Output
    return [pscustomobject]@{ Result = 'Updated'; Detail = "$n new commit(s) from $($up.Output)" }
}

function Get-DGWorkspaceRepositoryDiscovery {
    <#
        Lists the git checkouts in a workspace folder (one and two levels down) as a ready-to-paste
        "repositories" section for its definition. Reads only remote addresses.
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Workspace)
    $w = Get-DGWorkspace -Id $Workspace
    if (-not (Test-Path -LiteralPath $w.Path -PathType Container)) { throw "Workspace folder not found: $($w.Path)" }
    $dirs = @(Get-ChildItem -LiteralPath $w.Path -Directory) + @(Get-ChildItem -LiteralPath $w.Path -Directory | Where-Object { -not (Test-Path -LiteralPath (Join-Path $_.FullName '.git')) } | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Directory -ErrorAction SilentlyContinue })
    $entries = foreach ($d in $dirs | Sort-Object FullName) {
        if (-not (Test-Path -LiteralPath (Join-Path $d.FullName '.git'))) { continue }
        $o = Invoke-DGGit @('-C', $d.FullName, 'remote', 'get-url', 'origin')
        $rel = [System.IO.Path]::GetRelativePath($w.Path, $d.FullName)
        if ($o.ExitCode -ne 0 -or -not $o.Output) { Write-Warning "$rel has no origin remote; not listed."; continue }
        $e = [ordered]@{ url = $o.Output }
        if ($rel -ne (Get-DGRepositoryFolderName $o.Output)) { $e.directory = $rel -replace '\\', '/' }
        [pscustomobject]$e
    }
    $json = ConvertTo-Json -InputObject @($entries) -Depth 3
    return "`"repositories`": $json"
}

function Invoke-DGWorkspaceRepository {
    <#
        dg-ws-repos: clones each workspace's missing repositories (Discover, Plan, Apply, Verify).
        Never changes an existing checkout; -Pull also fast-forwards clean checkouts that have an
        upstream. -Discover <ws> prints a "repositories" section from the checkouts already there.
        -WhatIf shows the plan.
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Apply')]
    param(
        [Parameter(ParameterSetName = 'Apply', Position = 0)][Parameter(ParameterSetName = 'Discover', Position = 0, Mandatory)][string]$Workspace,
        [Parameter(ParameterSetName = 'Apply')][switch]$Pull,
        [Parameter(ParameterSetName = 'Discover', Mandatory)][switch]$Discover
    )
    if ($Discover) { return (Get-DGWorkspaceRepositoryDiscovery -Workspace $Workspace) }
    if ($Workspace) { $null = Get-DGWorkspace -Id $Workspace }
    $plan = @(Get-DGRepositoryPlan -Workspace $Workspace)
    if (-not $plan) { Write-Host "No repositories declared$(if ($Workspace) { " for '$Workspace'" }) (workspace definitions: 'repositories')." -ForegroundColor DarkGray; return }
    foreach ($s in $plan) {
        $item = $s.Directory
        switch ($s.Action) {
            'Clone' {
                if (-not $PSCmdlet.ShouldProcess($s.Path, "git clone $($s.Url)")) { New-DGSyncResult $s.Workspace $item 'Clone' 'WhatIf' $s.Url; continue }
                $parent = Split-Path -Parent $s.Path
                if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
                $c = Invoke-DGGit @('clone', '--quiet', $s.Url, $s.Path)
                if ($c.ExitCode -ne 0) { New-DGSyncResult $s.Workspace $item 'Clone' 'Failed' ((($c.Output -split "`n") | Select-Object -First 2) -join ' '); continue }
                # Verify: the folder is now a checkout of the declared address.
                $o = Invoke-DGGit @('-C', $s.Path, 'remote', 'get-url', 'origin')
                if ($o.ExitCode -eq 0 -and (ConvertTo-DGRepositoryKey $o.Output) -eq (ConvertTo-DGRepositoryKey $s.Url)) { New-DGSyncResult $s.Workspace $item 'Clone' 'Cloned' $s.Url }
                else { New-DGSyncResult $s.Workspace $item 'Clone' 'VerifyFailed' "after cloning, origin is '$($o.Output)'" }
            }
            'Present' {
                if (-not $Pull) { New-DGSyncResult $s.Workspace $item 'Present' 'OK' $s.Path; continue }
                if (-not $PSCmdlet.ShouldProcess($s.Path, 'git pull --ff-only')) { New-DGSyncResult $s.Workspace $item 'Pull' 'WhatIf' $s.Path; continue }
                $u = Update-DGRepositoryCheckout -Path $s.Path
                New-DGSyncResult $s.Workspace $item 'Pull' $u.Result $u.Detail
            }
            default { New-DGSyncResult $s.Workspace $item $s.Action 'Skipped' $s.Detail }
        }
    }
}

#endregion

#region Workspace files

function Get-DGWorkspaceFileStatePath { [CmdletBinding()] param() [System.IO.Path]::Join((Get-DGInstallRoot), 'workspaces', 'files.json') }

function Get-DGWorkspaceFileState {
    [CmdletBinding()] param()
    $path = Get-DGWorkspaceFileStatePath
    if (Test-Path -LiteralPath $path) {
        $s = Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
        if ($s -and $s.ContainsKey('workspaces') -and $s.workspaces -is [hashtable]) { return $s }
    }
    return @{ schemaVersion = 1; workspaces = @{} }
}

function Get-DGWorkspaceFilePlan {
    <#
        Discover + Plan for each workspace's declared files. Compares the file here (live), the
        installed configuration's copy, the configuration checkout's copy and what DeviceGuider last
        applied or captured. Actions:
          InSync       the file matches the configuration
          Create       missing here
          Update       unchanged here since applied; the configuration has a newer version
          ChangedHere  edited here since applied; the configuration did not change (capture it)
          Differs      here before DeviceGuider managed it, with other content (capture or -Force)
          Conflict     changed both here and in the configuration
          NotInstalled the configuration checkout has a version not installed yet (Install.ps1 / dg-sync)
          Release      no longer declared; DeviceGuider forgets it and leaves the file as it is
          Blocked      the workspace folder is missing
    #>
    [CmdletBinding()] param([string]$Workspace)
    $defs = @(Get-DGWorkspaceDefinition)
    $state = Get-DGWorkspaceFileState
    $source = Get-DGSourceConfigPath
    foreach ($w in @(Get-DGWorkspace)) {
        if ($Workspace -and $w.Id -ne $Workspace) { continue }
        $d = $defs | Where-Object Workspace -eq $w.Id
        $want = if ($d) { @($d.Files) } else { @() }
        $applied = if ($state.workspaces.ContainsKey($w.Id)) { $state.workspaces[$w.Id] } else { @{} }
        foreach ($f in $want) {
            $live = [System.IO.Path]::Join($w.Path, $f.Path)
            $sourceFile = if ($source) { [System.IO.Path]::Join($source, 'assets', $f.Source) } else { $null }
            $step = {
                param($a, $detail)
                [pscustomobject]@{ Workspace = $w.Id; Path = $f.Path; Source = $f.Source; LivePath = $live; ConfigFile = $f.SourcePath; SourceFile = $sourceFile; Action = $a; Detail = $detail; Hash = $L; ConfigHash = $C }
            }
            $L = $null; $C = Get-DGFileHash $f.SourcePath
            if (-not (Test-Path -LiteralPath $w.Path -PathType Container)) { & $step 'Blocked' "workspace folder missing: $($w.Path)"; continue }
            $L = Get-DGFileHash $live
            $S = if ($sourceFile) { Get-DGFileHash $sourceFile } else { $null }
            $A = if ($applied.ContainsKey($f.Path)) { [string]$applied[$f.Path].sha256 } else { $null }
            if ($S -and $S -ne $C) { & $step 'NotInstalled' $(if ($L -eq $S) { 'captured here; install the configuration to finish' } else { 'the configuration checkout has a newer version; install it first' }); continue }
            if (-not $C) {
                # Declared, but no copy in the configuration yet: the first -Capture brings it in.
                if ($L) { & $step 'NotCaptured' 'not in the configuration yet' } else { & $step 'Absent' 'not here and not in the configuration yet' }
                continue
            }
            if ($L -eq $C) { & $step 'InSync' ''; continue }
            if (-not $L) { & $step 'Create' $(if ($A) { 'deleted here since it was applied' } else { 'not on this device' }); continue }
            if (-not $A) { & $step 'Differs' 'already here with other content, not yet managed by DeviceGuider'; continue }
            if ($L -eq $A) { & $step 'Update' 'the configuration has a newer version'; continue }
            if ($C -eq $A) { & $step 'ChangedHere' 'edited here since it was applied'; continue }
            & $step 'Conflict' 'changed both here and in the configuration'
        }
        $wantPaths = @($want | ForEach-Object { $_.Path.ToLowerInvariant() })
        foreach ($k in @($applied.Keys | Where-Object { $_.ToLowerInvariant() -notin $wantPaths } | Sort-Object)) {
            [pscustomobject]@{ Workspace = $w.Id; Path = $k; Source = ''; LivePath = [System.IO.Path]::Join($w.Path, $k); ConfigFile = $null; SourceFile = $null; Action = 'Release'; Detail = 'no longer in the configuration; the file is left as it is'; Hash = $null; ConfigHash = $null }
        }
    }
}

function Invoke-DGWorkspaceFile {
    <#
        dg-ws-files: brings each workspace's declared files in step with the configuration.
          (default)  creates missing files and updates files unchanged here since they were applied;
                     a file changed here (ChangedHere, Differs, Conflict) is kept, unless -Force
                     (the file here is backed up to <InstallRoot>\backups\workspaces first).
          -Capture   copies files changed here (ChangedHere, Differs; Conflict with -Force) into the
                     configuration checkout. Commit and push them there, then Install.ps1 or dg-sync.
        -WhatIf shows the plan.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Position = 0)][string]$Workspace, [switch]$Capture, [switch]$Force)
    if ($Workspace) { $null = Get-DGWorkspace -Id $Workspace }
    $plan = @(Get-DGWorkspaceFilePlan -Workspace $Workspace)
    if (-not $plan) { Write-Host "No workspace files declared$(if ($Workspace) { " for '$Workspace'" }) (workspace definitions: 'files')." -ForegroundColor DarkGray; return }
    $source = Get-DGSourceConfigPath
    $state = Get-DGWorkspaceFileState
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $now = (Get-Date).ToString('o')
    $changed = $false
    $record = {
        param($s, $hash)
        if (-not $state.workspaces.ContainsKey($s.Workspace)) { $state.workspaces[$s.Workspace] = @{} }
        $state.workspaces[$s.Workspace][$s.Path] = @{ source = $s.Source; sha256 = $hash; at = $now }
        Set-Variable -Name changed -Value $true -Scope 1
    }
    $results = foreach ($s in $plan) {
        $item = $s.Path
        $applyIt = -not $Capture -and ($s.Action -in 'Create', 'Update' -or ($Force -and $s.Action -in 'ChangedHere', 'Differs', 'Conflict'))
        $captureIt = $Capture -and ($s.Action -in 'ChangedHere', 'Differs', 'NotCaptured' -or ($Force -and $s.Action -eq 'Conflict'))
        if ($applyIt) {
            if (-not $PSCmdlet.ShouldProcess($s.LivePath, "$($s.Action): write from configuration assets\$($s.Source)")) { New-DGSyncResult $s.Workspace $item $s.Action 'WhatIf' $s.Detail; continue }
            if ($s.Hash) {
                $backup = [System.IO.Path]::Join((Get-DGInstallRoot), 'backups', 'workspaces', "$($s.Workspace)-$(($s.Path -replace '[\\/]', '_'))-$stamp")
                New-Item -ItemType Directory -Path (Split-Path -Parent $backup) -Force | Out-Null
                Copy-Item -LiteralPath $s.LivePath -Destination $backup -Force
            }
            New-Item -ItemType Directory -Path (Split-Path -Parent $s.LivePath) -Force | Out-Null
            Copy-Item -LiteralPath $s.ConfigFile -Destination $s.LivePath -Force
            $h = Get-DGFileHash $s.LivePath
            & $record $s $h
            if ($h -eq $s.ConfigHash) { New-DGSyncResult $s.Workspace $item $s.Action 'Applied' $(if ($s.Hash) { "previous version backed up ($stamp)" } else { $s.Detail }) }
            else { New-DGSyncResult $s.Workspace $item $s.Action 'VerifyFailed' 'the file does not match the configuration after writing' }
            continue
        }
        if ($captureIt) {
            if (-not $source) { New-DGSyncResult $s.Workspace $item $s.Action 'Blocked' 'no configuration checkout on this device (device.json configPath)'; continue }
            $target = [System.IO.Path]::Join($source, 'assets', $s.Source)
            if (-not $PSCmdlet.ShouldProcess($target, "Capture $($s.LivePath)")) { New-DGSyncResult $s.Workspace $item 'Capture' 'WhatIf' $s.Detail; continue }
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            Copy-Item -LiteralPath $s.LivePath -Destination $target -Force
            & $record $s $s.Hash
            if ((Get-DGFileHash $target) -eq $s.Hash) { New-DGSyncResult $s.Workspace $item 'Capture' 'Captured' "into $target; commit it there, then Install.ps1 (or dg-sync)" }
            else { New-DGSyncResult $s.Workspace $item 'Capture' 'VerifyFailed' "$target does not match after copying" }
            continue
        }
        switch ($s.Action) {
            'InSync' {
                if (-not $WhatIfPreference) {
                    $a = if ($state.workspaces.ContainsKey($s.Workspace) -and $state.workspaces[$s.Workspace].ContainsKey($s.Path)) { $state.workspaces[$s.Workspace][$s.Path].sha256 } else { $null }
                    if ($a -ne $s.Hash) { & $record $s $s.Hash }
                }
                New-DGSyncResult $s.Workspace $item 'InSync' 'OK' ''
            }
            'Release' {
                if ($WhatIfPreference) { New-DGSyncResult $s.Workspace $item 'Release' 'WhatIf' $s.Detail; continue }
                [void]$state.workspaces[$s.Workspace].Remove($s.Path)
                if ($state.workspaces[$s.Workspace].Count -eq 0) { [void]$state.workspaces.Remove($s.Workspace) }
                $changed = $true
                New-DGSyncResult $s.Workspace $item 'Release' 'Released' $s.Detail
            }
            { $_ -in 'ChangedHere', 'Differs' } {
                New-DGSyncResult $s.Workspace $item $s.Action 'Kept' $(if ($Capture) { $s.Detail } else { "$($s.Detail); dg-ws-files -Capture to keep this version, or -Force to replace it" })
            }
            'Conflict' { New-DGSyncResult $s.Workspace $item 'Conflict' 'Kept' "$($s.Detail); compare $($s.LivePath) with assets\$($s.Source), then -Capture -Force (keep this one) or -Force (take the configuration's)" }
            'NotInstalled' { New-DGSyncResult $s.Workspace $item 'NotInstalled' 'Skipped' "$($s.Detail) (Install.ps1 or dg-sync)" }
            'NotCaptured' { New-DGSyncResult $s.Workspace $item 'NotCaptured' 'Kept' "$($s.Detail); dg-ws-files $($s.Workspace) -Capture brings it in" }
            'Absent' { New-DGSyncResult $s.Workspace $item 'Absent' 'OK' $s.Detail }
            'Create' { New-DGSyncResult $s.Workspace $item 'Create' 'Skipped' 'use dg-ws-files without -Capture to create it' }
            'Update' { New-DGSyncResult $s.Workspace $item 'Update' 'Skipped' 'use dg-ws-files without -Capture to update it' }
            default { New-DGSyncResult $s.Workspace $item $s.Action 'Skipped' $s.Detail }
        }
    }
    if ($changed) {
        $state.schemaVersion = 1
        $sp = Get-DGWorkspaceFileStatePath
        New-Item -ItemType Directory -Path (Split-Path -Parent $sp) -Force | Out-Null
        Write-DGJson -Path $sp -InputObject $state
    }
    return $results
}

#endregion

#region Commit identity

function Get-DGIdentityFilePath { [CmdletBinding()] param([Parameter(Mandatory)][string]$Workspace) [System.IO.Path]::Join((Get-DGInstallRoot), 'git', "$Workspace.gitconfig") }

function Get-DGIdentityCondition {
    <# The includeIf condition for a workspace folder: every repository below it, any letter case. #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Path)
    "gitdir/i:$(($Path -replace '\\', '/').TrimEnd('/'))/"
}

function Get-DGGitInclude {
    <# includeIf entries of the global git configuration: Condition and Path. #>
    [CmdletBinding()] param()
    $r = Invoke-DGGit @('config', '--global', '--get-regexp', '^includeif\..*\.path$')
    if ($r.ExitCode -ne 0 -or -not $r.Output) { return }
    foreach ($line in $r.Output -split "`n") {
        if ($line -match '^includeif\.(.+)\.path (.+)$') { [pscustomobject]@{ Condition = $Matches[1]; Path = $Matches[2].Trim() } }
    }
}

function Get-DGWorkspaceIdentity {
    <#
        Each workspace's commit identity on this device. Source: 'configuration' (the definition's git
        section: the same on every device) or 'device' (set here with dg-ws-identity -Email).
        State: Applied; NotApplied (the identity file or its include is missing, or the include is for
        an old folder); Outdated (the configuration's identity differs from the one applied); None.
    #>
    [CmdletBinding()] param([string]$Workspace)
    $includes = @(Get-DGGitInclude)
    $defs = @(Get-DGWorkspaceDefinition)
    foreach ($w in @(Get-DGWorkspace)) {
        if ($Workspace -and $w.Id -ne $Workspace) { continue }
        $d = $defs | Where-Object Workspace -eq $w.Id
        $want = if ($d -and $d.Git) { $d.Git } else { $null }
        $file = Get-DGIdentityFilePath $w.Id
        $cond = Get-DGIdentityCondition $w.Path
        $r = [ordered]@{ PSTypeName = 'DeviceGuider.WorkspaceIdentity'; Workspace = $w.Id; Email = ''; Name = ''; Source = ''; State = 'None'; Detail = ''; File = $file; Condition = $cond; WantEmail = ''; WantName = '' }
        $exists = Test-Path -LiteralPath $file -PathType Leaf
        if ($exists) {
            $r.Email = (Invoke-DGGit @('config', '--file', $file, 'user.email')).Output
            $r.Name = (Invoke-DGGit @('config', '--file', $file, 'user.name')).Output
        }
        if ($want) {
            $r.Source = 'configuration'; $r.WantEmail = $want.UserEmail; $r.WantName = $want.UserName
            if (-not $exists) { $r.State = 'NotApplied'; $r.Detail = "$($want.UserEmail) from the configuration, not applied on this device yet"; [pscustomobject]$r; continue }
            if ($r.Email -ne $want.UserEmail -or $r.Name -ne $want.UserName) { $r.State = 'Outdated'; $r.Detail = "the configuration says $($want.UserEmail)$(if ($want.UserName) { " ($($want.UserName))" })"; [pscustomobject]$r; continue }
        }
        elseif ($exists) { $r.Source = 'device' }
        else { [pscustomobject]$r; continue }
        $mine = @($includes | Where-Object { Test-DGSamePath $_.Path $file })
        if ($mine | Where-Object { $_.Condition -eq $cond }) { $r.State = 'Applied'; $r.Detail = "repositories in $($w.Path) ($(if ($r.Source -eq 'configuration') { 'from the configuration' } else { 'this device only' }))" }
        else { $r.State = 'NotApplied'; $r.Detail = $(if ($mine) { "included for another folder ($($mine[0].Condition))" } else { 'not included in the global git configuration' }) }
        [pscustomobject]$r
    }
}

function Write-DGIdentityFile([string]$Workspace, [string]$Email, [string]$Name) {
    $file = Get-DGIdentityFilePath $Workspace
    New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
    if (-not (Test-Path -LiteralPath $file)) { Set-Content -LiteralPath $file -Value "# Managed by DeviceGuider (dg-ws-identity): the commit identity for workspace $Workspace's repositories." -Encoding utf8NoBOM }
    $r = Invoke-DGGit @('config', '--file', $file, 'user.email', $Email)
    if ($r.ExitCode -ne 0) { throw "Writing the identity failed: $($r.Output)" }
    if ($Name) { $r = Invoke-DGGit @('config', '--file', $file, 'user.name', $Name); if ($r.ExitCode -ne 0) { throw "Writing the identity failed: $($r.Output)" } }
    else { $null = Invoke-DGGit @('config', '--file', $file, '--unset', 'user.name') }
}

function Set-DGWorkspaceIdentityInclude([string]$Workspace) {
    <# Includes the workspace's identity file for its current folder, and drops includes of it for old folders. #>
    $file = Get-DGIdentityFilePath $Workspace
    $cond = Get-DGIdentityCondition (Get-DGWorkspace -Id $Workspace).Path
    foreach ($i in @(Get-DGGitInclude | Where-Object { (Test-DGSamePath $_.Path $file) -and $_.Condition -ne $cond })) {
        $r = Invoke-DGGit @('config', '--global', '--unset-all', "includeIf.$($i.Condition).path"); if ($r.ExitCode -ne 0) { throw "Removing an old include failed: $($r.Output)" }
    }
    if (-not (Get-DGGitInclude | Where-Object { (Test-DGSamePath $_.Path $file) -and $_.Condition -eq $cond })) {
        $r = Invoke-DGGit @('config', '--global', '--add', "includeIf.$cond.path", ($file -replace '\\', '/')); if ($r.ExitCode -ne 0) { throw "Including the identity failed: $($r.Output)" }
    }
}

function Set-DGWorkspaceIdentity {
    <#
        dg-ws-identity: the git identity commits use in a workspace's repositories.
          dg-ws-identity                          show every workspace's identity
          dg-ws-identity -Apply                   apply every identity on this device: the ones in the
                                                  configuration (definition: "git": { "userEmail", "userName" }),
                                                  and re-include all of them for the current folders
          dg-ws-identity <ws> -Email <address>    for a workspace without a git section: this device only
          dg-ws-identity <ws> -Remove             remove a device-only identity
        The identity is written to <InstallRoot>\git\<ws>.gitconfig and included from the global git
        configuration with includeIf "gitdir/i:<workspace folder>/". A repository's own user.email
        (git config --local) still takes precedence.
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Show')]
    param(
        [Parameter(ParameterSetName = 'Set', Position = 0, Mandatory)][Parameter(ParameterSetName = 'Remove', Position = 0, Mandatory)][Parameter(ParameterSetName = 'Show', Position = 0)][string]$Workspace,
        [Parameter(ParameterSetName = 'Set', Mandatory)][string]$Email,
        [Parameter(ParameterSetName = 'Set')][string]$Name,
        [Parameter(ParameterSetName = 'Remove', Mandatory)][switch]$Remove,
        [Parameter(ParameterSetName = 'Apply', Mandatory)][switch]$Apply
    )
    if (-not (Get-Command -Name 'git' -CommandType Application -ErrorAction SilentlyContinue)) { throw 'git is not installed.' }
    if ($Workspace) { $null = Get-DGWorkspace -Id $Workspace }
    $fromConfig = { param($id) $d = Get-DGWorkspaceDefinition -Id $id; $d -and $d.Git }
    switch ($PSCmdlet.ParameterSetName) {
        'Show' { return (Get-DGWorkspaceIdentity -Workspace $Workspace) }
        'Set' {
            if (& $fromConfig $Workspace) { throw "Workspace '$Workspace' takes its commit identity from the configuration (git.userEmail in workspaces\$Workspace.json). Change it there, then dg-ws-identity -Apply (or dg-sync)." }
            if ($Email -notmatch '^[^@\s<>]+@[^@\s<>]+$') { throw "'$Email' is not an email address." }
            if (-not $PSCmdlet.ShouldProcess("$(Get-DGIdentityFilePath $Workspace) and the global git configuration", "Commit identity for '$Workspace' on this device: $Email")) { return }
            Write-DGIdentityFile $Workspace $Email $Name
            Set-DGWorkspaceIdentityInclude $Workspace
            return (Get-DGWorkspaceIdentity -Workspace $Workspace)
        }
        'Remove' {
            if (& $fromConfig $Workspace) { throw "Workspace '$Workspace' takes its commit identity from the configuration; remove its git section there first." }
            $file = Get-DGIdentityFilePath $Workspace
            if (-not $PSCmdlet.ShouldProcess("$file and the global git configuration", "Remove the commit identity for '$Workspace'")) { return }
            foreach ($i in @(Get-DGGitInclude | Where-Object { Test-DGSamePath $_.Path $file })) {
                $r = Invoke-DGGit @('config', '--global', '--unset-all', "includeIf.$($i.Condition).path"); if ($r.ExitCode -ne 0) { throw "Removing the include failed: $($r.Output)" }
            }
            Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
            return (Get-DGWorkspaceIdentity -Workspace $Workspace)
        }
        'Apply' {
            foreach ($i in @(Get-DGWorkspaceIdentity | Where-Object State -in 'NotApplied', 'Outdated')) {
                $what = if ($i.Source -eq 'configuration') { "$($i.WantEmail) from the configuration" } else { $i.Email }
                if (-not $PSCmdlet.ShouldProcess('the global git configuration', "Commit identity for '$($i.Workspace)': $what ($($i.Condition))")) { continue }
                if ($i.Source -eq 'configuration') { Write-DGIdentityFile $i.Workspace $i.WantEmail $i.WantName }
                Set-DGWorkspaceIdentityInclude $i.Workspace
            }
            return (Get-DGWorkspaceIdentity)
        }
    }
}

#endregion

#region Status rows (dg-map and dg-doctor)

function Test-DGWorkspaceContent {
    <# Rows for dg-map and dg-doctor: repositories, workspace files and commit identity per workspace. Local only. #>
    [CmdletBinding()] param()
    $row = { param($ws, $svc, $state, $summary, $detail = '', $remedy = '') [pscustomobject]@{ PSTypeName = 'DeviceGuider.ContextResult'; Workspace = $ws; Service = $svc; State = $state; Summary = $summary; Detail = $detail; Remedy = $remedy } }
    $repoPlan = @(Get-DGRepositoryPlan)
    foreach ($g in $repoPlan | Group-Object Workspace) {
        $steps = @($g.Group)
        $missing = @($steps | Where-Object Action -eq 'Clone')
        $odd = @($steps | Where-Object Action -in 'OtherRemote', 'NotRepository', 'Blocked')
        if ($odd) { & $row $g.Name 'Repositories' Warn "$($odd.Count) need a look" (($odd | ForEach-Object { "$($_.Directory): $($_.Detail)" }) -join '; ') 'Move the folder aside or fix the definition, then dg-ws-repos.' }
        elseif ($missing) { & $row $g.Name 'Repositories' Missing "missing: $($missing.Directory -join ', ')" "$($steps.Count - $missing.Count) of $($steps.Count) here" "dg-ws-repos $($g.Name)" }
        else { & $row $g.Name 'Repositories' OK "$($steps.Count) here" ($steps.Directory -join ', ') }
    }
    foreach ($g in @(Get-DGWorkspaceFilePlan) | Group-Object Workspace) {
        $steps = @($g.Group | Where-Object Action -ne 'Release')
        if (-not $steps) { continue }
        $by = { param([string[]]$a) @($steps | Where-Object Action -in $a) }
        $files = { param($s) ($s | ForEach-Object { $_.Path }) -join ', ' }
        if (($x = & $by 'Conflict', 'Blocked')) { & $row $g.Name 'Workspace files' Warn "$($x[0].Action.ToLowerInvariant()): $(& $files $x)" $x[0].Detail "dg-ws-files $($g.Name) -WhatIf, then -Capture -Force or -Force" }
        elseif (($x = & $by 'ChangedHere', 'Differs', 'NotCaptured')) { & $row $g.Name 'Workspace files' Warn "$(if ($x[0].Action -eq 'NotCaptured') { 'not captured yet' } else { 'changed here' }): $(& $files $x)" 'not in the configuration yet' "dg-ws-files $($g.Name) -Capture, then commit the configuration" }
        elseif (($x = & $by 'NotInstalled')) { & $row $g.Name 'Workspace files' Warn "not installed: $(& $files $x)" $x[0].Detail 'Commit and push the configuration, then dg-sync (or Install.ps1).' }
        elseif (($x = & $by 'Create', 'Update')) { & $row $g.Name 'Workspace files' Missing "$(($x | ForEach-Object { "$($_.Action.ToLowerInvariant()) $($_.Path)" }) -join ', ')" '' "dg-ws-files $($g.Name)" }
        elseif (($x = & $by 'Absent')) { & $row $g.Name 'Workspace files' Info "none yet: $(& $files $x)" 'declared, but neither here nor in the configuration' }
        else { & $row $g.Name 'Workspace files' OK (& $files $steps) 'in step with the configuration' }
    }
    $withRepos = @($repoPlan | ForEach-Object { $_.Workspace } | Sort-Object -Unique)
    $globalEmail = (Invoke-DGGit @('config', '--global', 'user.email')).Output
    foreach ($i in @(Get-DGWorkspaceIdentity)) {
        switch ($i.State) {
            'Applied' { & $row $i.Workspace 'Commit identity' OK $i.Email $i.Detail }
            'NotApplied' { & $row $i.Workspace 'Commit identity' Warn "$(if ($i.WantEmail) { $i.WantEmail } else { $i.Email }), not applied" $i.Detail 'dg-ws-identity -Apply' }
            'Outdated' { & $row $i.Workspace 'Commit identity' Warn "$($i.Email), outdated" $i.Detail 'dg-ws-identity -Apply' }
            default {
                if ($i.Workspace -notin $withRepos) { continue }
                if ($globalEmail) { & $row $i.Workspace 'Commit identity' Info 'global user.email' 'no workspace identity: new clones commit with the global email' "dg-ws-identity $($i.Workspace) -Email <address>" }
                else { & $row $i.Workspace 'Commit identity' Warn 'none' 'no workspace or global user.email: commits in new clones will be refused' "dg-ws-identity $($i.Workspace) -Email <address>" }
            }
        }
    }
}

#endregion

#region dg-sync

function Get-DGRepositoryTop([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $r = Invoke-DGGit @('-C', $Path, 'rev-parse', '--show-toplevel')
    if ($r.ExitCode -ne 0) { return $null }
    return [System.IO.Path]::GetFullPath($r.Output)
}

function Invoke-DGSync {
    <#
        dg-sync: brings this device up to date with your other devices, in one command.
          1. Pulls the engine, the configuration and any configuration layers (fast-forward, clean
             checkouts only; a checkout with local changes is left alone and reported).
          2. If the engine changed: Test.ps1 (unless -SkipTests). Then Install.ps1 (unless -SkipInstall).
          3. With the new runtime: dg-ws-repos (clones what is missing; -Repositories also pulls
             every declared repository), dg-ws-files (applies configuration changes; never replaces a
             file edited here) and dg-ws-identity -Apply.
        Pushing stays yours: dg-sync reports configuration changes that are not committed or pushed.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([switch]$Repositories, [switch]$SkipTests, [switch]$SkipInstall)
    $device = Get-DGDevice
    $engine = [string](Get-DGDeviceSetting -Name 'sourcePath' -Device $device)
    $configPath = [string](Get-DGDeviceSetting -Name 'configPath' -Device $device)
    $checkouts = [System.Collections.Generic.List[object]]::new()
    $add = { param($label, $path) $top = Get-DGRepositoryTop $path; if ($top -and -not ($checkouts | Where-Object { Test-DGSamePath $_.Path $top })) { $checkouts.Add([pscustomobject]@{ Label = $label; Path = $top }) } }
    & $add 'engine' $engine
    & $add 'configuration' $configPath
    $manifestPath = Join-Path (Get-DGRuntimeRoot) 'manifest.json'
    if (Test-Path -LiteralPath $manifestPath) {
        $m = Read-DGJson -Path $manifestPath -Description 'Runtime manifest'
        if ($null -ne $m.PSObject.Properties['layers']) { foreach ($l in @($m.layers | Where-Object { $null -ne $_ })) { & $add "layer $($l.name)" $l.path } }
    }
    Write-Host 'DeviceGuider sync' -ForegroundColor White
    Write-Host '  1. Pull' -ForegroundColor White
    $engineChanged = $false
    foreach ($c in $checkouts) {
        if (-not $PSCmdlet.ShouldProcess($c.Path, 'git pull --ff-only')) { Write-Host "     WOULD PULL $($c.Label): $($c.Path)" -ForegroundColor Cyan; continue }
        $u = Update-DGRepositoryCheckout -Path $c.Path
        $color = @{ Updated = 'Green'; UpToDate = 'Gray'; Skipped = 'Yellow'; Failed = 'Red' }[$u.Result]
        Write-Host ("     {0,-9} {1}: {2}" -f $u.Result, $c.Label, $u.Detail) -ForegroundColor $color
        if ($c.Label -eq 'engine' -and $u.Result -eq 'Updated') { $engineChanged = $true }
        if ($c.Label -eq 'configuration') {
            $ahead = Invoke-DGGit @('-C', $c.Path, 'rev-list', '--count', '@{u}..HEAD')
            if ($ahead.ExitCode -eq 0 -and [int]$ahead.Output -gt 0) { Write-Host "               $($ahead.Output) configuration commit(s) not pushed yet: git -C '$($c.Path)' push" -ForegroundColor Yellow }
            if ($u.Result -eq 'Skipped' -and $u.Detail -like 'local changes*') { Write-Host "               commit them (for example captured workspace files), then push" -ForegroundColor Yellow }
        }
    }
    $installed = $false
    if (-not $SkipInstall) {
        Write-Host '  2. Test and install' -ForegroundColor White
        $hasInstaller = $engine -and (Test-Path -LiteralPath (Join-Path $engine 'Install.ps1'))
        if (-not $hasInstaller -and -not $WhatIfPreference) { throw "Engine checkout not found ('$engine'); run Install.ps1 from it once." }
        if ($WhatIfPreference) {
            if ($engineChanged -and -not $SkipTests) { Write-Host "     WOULD RUN $engine\Test.ps1" -ForegroundColor Cyan }
            Write-Host "     WOULD RUN $engine\Install.ps1" -ForegroundColor Cyan
        }
        else {
            $pwsh = (Get-Process -Id $PID).Path
            if ($engineChanged -and -not $SkipTests) {
                & $pwsh -NoProfile -NonInteractive -File (Join-Path $engine 'Test.ps1') -Output None
                if ($LASTEXITCODE -ne 0) { throw "Test.ps1 reported $LASTEXITCODE failed test(s); nothing was installed. Run it in $engine to see them." }
                Write-Host '     tests passed' -ForegroundColor Green
            }
            & $pwsh -NoProfile -NonInteractive -File (Join-Path $engine 'Install.ps1') | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Install.ps1 failed (exit $LASTEXITCODE). Run it in $engine to see why; the previous runtime is still installed." }
            Write-Host "     installed v$((Read-DGJson -Path $manifestPath -Description 'Runtime manifest').version)" -ForegroundColor Green
            $installed = $true
        }
    }
    Write-Host '  3. Workspaces' -ForegroundColor White
    $content = {
        param([bool]$Pull, [bool]$WhatIfOnly)
        Invoke-DGWorkspaceRepository -Pull:$Pull -WhatIf:$WhatIfOnly | Where-Object { $_.Result -ne 'OK' -and $_.Result -ne 'UpToDate' }
        Invoke-DGWorkspaceFile -WhatIf:$WhatIfOnly | Where-Object { $_.Result -ne 'OK' }
        if (-not $WhatIfOnly) { $null = Set-DGWorkspaceIdentity -Apply }
    }
    if ($installed) {
        # The new runtime, in a clean process: this session still has the old modules loaded.
        $loader = Join-Path (Get-DGRuntimeRoot) 'DeviceGuider.Profile.ps1'
        $cmd = ". '$($loader -replace "'", "''")'; `$r = & { $($content.ToString()) } $([bool]$Repositories ? '$true' : '$false') `$false; if (`$r) { `$r | Format-Table -AutoSize | Out-String -Width 200 } else { '     nothing to do' }"
        & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $cmd
        Write-Host '  Open a new PowerShell session to use the new runtime here.' -ForegroundColor Green
    }
    else {
        $r = @(& $content ([bool]$Repositories) ([bool]$WhatIfPreference))
        if ($r) { $r | Format-Table -AutoSize | Out-String -Width 200 | Write-Host } else { Write-Host '     nothing to do' -ForegroundColor Gray }
    }
}

#endregion

#region Diagnostics

Register-DGProvider -Name 'Sync' -Order 35 -Status {
    [ordered]@{
        WorkspaceRepositories = (@(Get-DGRepositoryPlan) | Group-Object Workspace | ForEach-Object { "$($_.Name)=$(@($_.Group | Where-Object Action -eq 'Present').Count)/$($_.Count)" }) -join ', '
    }
} -Doctor {
    param([switch]$SkipIdentity)
    $area = 'Workspace content'
    $map = @{ OK = 'OK'; Info = 'INFO'; Warn = 'WARN'; Missing = 'WARN'; Mismatch = 'FAIL' }
    try { foreach ($r in Test-DGWorkspaceContent) { New-DGCheck $area "$($r.Workspace) $($r.Service.ToLowerInvariant())" $map[$r.State] "$($r.Summary)$(if ($r.Detail) { " - $($r.Detail)" })" $r.Remedy } }
    catch { New-DGCheck $area 'Workspace content' FAIL $_.Exception.Message 'Fix the repositories or files sections in config/workspaces/*.json and re-run Install.ps1.' }
}

#endregion

Set-Alias -Name dg-ws-repos -Value Invoke-DGWorkspaceRepository
Set-Alias -Name dg-ws-files -Value Invoke-DGWorkspaceFile
Set-Alias -Name dg-ws-identity -Value Set-DGWorkspaceIdentity
Set-Alias -Name dg-sync -Value Invoke-DGSync

Export-ModuleMember -Function * -Alias dg-ws-repos, dg-ws-files, dg-ws-identity, dg-sync
