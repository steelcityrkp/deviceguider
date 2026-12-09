# DeviceGuider engine: guidance for Claude

Device provisioning/stewardship engine. PowerShell 7.2+ on Windows. This repository is
**public** and holds no one's configuration. Read `docs/Architecture.md` before structural
changes and `docs/Configuration.md` before touching what belongs to configuration.

## Ground rules
- Discover > Plan > Apply > Verify. Adopt existing valid state; never overwrite it silently.
- Engine vs configuration: mechanisms go here; anything a user would choose or write
  differently belongs in their configuration repository. Never add personal names,
  organizations, paths, emails or org ids to this repository (examples use home/acme/globex).
- Never modify, move or delete the legacy Claude environment (`~/.claude`, `~/.claude.json*`)
  except through `operations/claude/RetireLegacy.ps1`, run explicitly by the operator.
- Never read out, copy or commit credentials, session history or org identifiers. Identity
  contracts are device-local (`%LOCALAPPDATA%\DeviceGuider\identities`).
- Provisioning and retirement are separate; installation never retires anything.

## Working on the code
- Source is not the runtime: after changing `modules/` or `operations/`, run `.\Test.ps1`,
  then `.\Install.ps1` to deploy (`dg-doctor` reports engine and configuration drift).
- Tests must stay hermetic: use `tests/TestHelpers.psm1` sandboxes, the mock `claude.exe` and
  `examples/config` as the fixture; never point a test at the real home, profile or Claude
  configuration directories.
- Modules run with `Set-StrictMode -Version 3.0` and `$ErrorActionPreference = 'Stop'`.
  Probe optional JSON properties with `$null -ne $obj.PSObject.Properties['name']`.
- Unset environment variables with `Remove-Item Env:NAME` (PowerShell turns `$null` into ''
  for .NET string arguments, which leaves an empty variable behind).
- Use `[System.IO.Path]::Join` for paths that may be on drives absent from this device.
- Keep machine-readable launcher output clean: host-only messages (`Write-Host`) and only for
  interactive launches.
- New capabilities follow the extension model in `docs/Architecture.md`.
- Releasing a version: bump `VERSION`, add its entry at the top of `CHANGELOG.md` in the same
  commit ("v0.N: ..."), then tag that commit `v<VERSION>` (annotated, message = the commit's
  subject). Tags stay local until the operator pushes.
- `tools/Inventory.ps1` is the exception to "PowerShell 7 only": it must stay standalone (no
  modules, runtime or configuration), read-only, offline by default, ASCII, and Windows
  PowerShell 5.1 compatible (`[System.IO.Path]::Combine`, not `Join`). It never reads secret
  contents; credential stores are recorded by presence only. See `docs/Inventory.md`.
  `tools/New-SetupAnswerFile.ps1` follows the same standalone, ASCII, 5.1 rules, and its answer
  file never automates disk partitioning.
