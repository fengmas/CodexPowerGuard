[CmdletBinding()]
param(
    [string]$Root = 'C:\ProgramData\CodexPowerGuard',
    [switch]$KeepData
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PowerGuard.psm1') -Force
Uninstall-PowerGuard -Root $Root -KeepData:$KeepData
Write-Host 'PowerGuard scheduled tasks removed.'
