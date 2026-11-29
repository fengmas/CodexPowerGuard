[CmdletBinding()]
param(
    [string]$Root = 'C:\ProgramData\CodexPowerGuard'
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PowerGuard.psm1') -Force

$paths = Get-PowerGuardPaths -Root $Root
$config = Get-PowerGuardConfig -Paths $paths
$secret = Unprotect-PowerGuardSecret -Paths $paths
$secretLength = $secret.Password.Length
$secret.Password = $null

$startup = Get-PowerGuardTaskSnapshot -TaskName 'Codex-PowerGuard-StartupNotify'
$wake = Get-PowerGuardTaskSnapshot -TaskName 'Codex-PowerGuard-WakeNotify'
$shutdown = Get-PowerGuardTaskSnapshot -TaskName 'Codex-PowerGuard-IdleShutdown'
$startupXml = $startup.Xml
$wakeXml = $wake.Xml
$shutdownXml = $shutdown.Xml
$acl = (& "$env:SystemRoot\System32\icacls.exe" $paths.Root).Trim()
$rootAclRestricted = ($acl -notmatch '(?m)^\s*(NT AUTHORITY\\)?(Users|Authenticated Users|Everyone):') -and
    ($acl -match 'SYSTEM:\(OI\)\(CI\)\(F\)') -and
    ($acl -match 'BUILTIN\\Administrators:\(OI\)\(CI\)\(F\)')

[pscustomobject]@{
    ConfigExists          = Test-Path -LiteralPath $paths.Config
    SecretExists          = Test-Path -LiteralPath $paths.Secret
    SecretUser            = $secret.UserName
    SecretLength          = $secretLength
    RootAclRestricted     = $rootAclRestricted
    Smtp                  = '{0}:{1}' -f $config.Smtp.Host, $config.Smtp.Port
    Recipients            = @($config.Recipients) -join ', '
    StartupTaskState      = $startup.State
    StartupRunsAsSystem   = $startupXml -match '<UserId>S-1-5-18</UserId>'
    StartupHasNoLogon     = $startupXml -notmatch '<LogonType>InteractiveToken</LogonType>'
    StartupHasBootTrigger = $startupXml -match '<BootTrigger>'
    StartupHasDelay       = $startupXml -match '<Delay>PT45S</Delay>'
    WakeTaskState         = $wake.State
    WakeRunsAsSystem      = $wakeXml -match '<UserId>S-1-5-18</UserId>'
    WakeHasEventTrigger   = $wakeXml -match '<EventTrigger>'
    WakeHasPowerEvent     = $wakeXml -match 'Power-Troubleshooter'
    ShutdownTaskState     = $shutdown.State
    ShutdownRunsAsUser    = $shutdownXml -match '<UserId>S-1-5-21-\d+-\d+-\d+-\d+</UserId>'
    ShutdownInteractive   = $shutdownXml -match '<LogonType>InteractiveToken</LogonType>'
    ShutdownHasDailyTrigger = $shutdownXml -match '<CalendarTrigger>'
    ShutdownHasRepetition = $shutdownXml -match '<Repetition>'
    Files                 = @(Get-ChildItem -LiteralPath $paths.Scripts -File | Select-Object -ExpandProperty Name) -join ', '
    Log                   = $paths.Log
} | Format-List
