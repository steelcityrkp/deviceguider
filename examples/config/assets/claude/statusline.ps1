# Example Claude Code status line, provisioned into every Claude environment by the
# 'statusline' item in claude.json. Claude Code pipes session JSON to stdin; each output line
# becomes a status line row. Prints: environment | model | context use | folder (branch).
$ErrorActionPreference = 'SilentlyContinue'
$data = [Console]::In.ReadToEnd() | ConvertFrom-Json

$parts = @()
if ($env:CLAUDE_CONFIG_DIR) { $parts += (Split-Path -Leaf $env:CLAUDE_CONFIG_DIR) -replace '^\.claude-', '' }
if ($data.model.display_name) { $parts += $data.model.display_name }
if ($null -ne $data.context_window.used_percentage) { $parts += ('ctx {0}%' -f [math]::Round($data.context_window.used_percentage)) }
$cwd = if ($data.workspace.current_dir) { $data.workspace.current_dir } else { $data.cwd }
if ($cwd) {
    $folder = Split-Path -Leaf $cwd
    $branch = git -C $cwd --no-optional-locks rev-parse --abbrev-ref HEAD 2>$null
    if ($branch -and $branch -ne 'HEAD') { $folder = "$folder ($branch)" }
    $parts += $folder
}
$parts -join ' | '
