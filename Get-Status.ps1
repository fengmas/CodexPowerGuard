[CmdletBinding()]
param(
    [string]$Root = (Join-Path $env:ProgramData 'PowerGuard')
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PowerGuard.psm1') -Force

$paths = Get-PowerGuardPaths -Root $Root
if (-not (Test-Path -LiteralPath $paths.Config -PathType Leaf)) {
    throw "PowerGuard is not configured at $Root."
}

$tasks = foreach ($name in Get-PowerGuardTaskNames) {
    Get-PowerGuardTaskSnapshot -TaskName $name
}
$config = Get-PowerGuardConfig -Paths $paths

[pscustomobject]@{
    Root           = $Root
    Smtp           = '{0}:{1}' -f $config.Smtp.Host, $config.Smtp.Port
    Recipients     = @($config.Recipients) -join ', '
    ShutdownWindow = '{0}-{1}' -f $config.Shutdown.StartTime, $config.Shutdown.EndTime
    IdleMinutes    = $config.Shutdown.IdleMinutes
    Countdown      = $config.Shutdown.CountdownSeconds
    Tasks          = @($tasks | ForEach-Object { '{0}={1}' -f $_.TaskName, $_.State }) -join '; '
    Log            = $paths.Log
} | Format-List
