[CmdletBinding()]
param(
    [string]$Root = (Join-Path $env:ProgramData 'PowerGuard'),
    [switch]$KeepData
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PowerGuard.psm1') -Force
Uninstall-PowerGuard -Root $Root -KeepData:$KeepData
Write-Host 'PowerGuard scheduled tasks removed.'
