$ErrorActionPreference = 'Stop'
$reports = Join-Path $PSScriptRoot 'reports'
New-Item -ItemType Directory -Path $reports -Force | Out-Null
& (Join-Path $PSScriptRoot 'Review-Prs.ps1') -Watch -Publish *> (Join-Path $reports 'startup-watcher.log')
