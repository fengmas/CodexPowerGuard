[CmdletBinding()]
param(
    [string]$Root = (Join-Path $env:ProgramData 'PowerGuard'),
    [string]$SmtpHost = 'smtp.163.com',
    [int]$SmtpPort = 465,
    [string]$SmtpFrom = '',
    [string]$SmtpUser = '',
    [string[]]$Recipients = @(),
    [string]$StartTime = '02:00',
    [string]$EndTime = '07:00',
    [ValidateRange(1, 1440)]
    [int]$IdleMinutes = 60,
    [ValidateRange(10, 600)]
    [int]$CountdownSeconds = 120,
    [switch]$InteractiveCredential,
    [string]$CredentialFile,
    [switch]$SkipEmailTest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$moduleSource = Join-Path $PSScriptRoot 'PowerGuard.psm1'
$startupSource = Join-Path $PSScriptRoot 'StartupNotify.ps1'
$shutdownSource = Join-Path $PSScriptRoot 'IdleShutdown.ps1'
foreach ($source in @($moduleSource, $startupSource, $shutdownSource)) {
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
        throw "Missing installer source: $source"
    }
}
Import-Module $moduleSource -Force

if ([string]::IsNullOrWhiteSpace($SmtpFrom)) {
    $SmtpFrom = $SmtpUser
}
if ([string]::IsNullOrWhiteSpace($SmtpUser)) {
    throw 'SmtpUser is required.'
}
$recipientInput = if (@($Recipients).Count -eq 0) { @($SmtpUser) } else { @($Recipients) }
$recipientList = @($recipientInput |
    ForEach-Object { ([string]$_ -split '[,;]') } |
    ForEach-Object { $_.Trim() } |
    Where-Object { $_ })
foreach ($recipient in $recipientList) {
    if ($recipient -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') {
        throw "Invalid recipient address: $recipient"
    }
}
if ($SmtpFrom -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') {
    throw "Invalid sender address: $SmtpFrom"
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this installer from an elevated PowerShell window.'
}

$paths = [pscustomobject]@{
    Root         = $Root
    Config       = Join-Path $Root 'config.json'
    Secret       = Join-Path $Root 'secrets\smtp.json'
    RuntimeState = Join-Path $Root 'state\boot-record.json'
    Log          = Join-Path $Root 'logs\powerguard.log'
    Scripts      = Join-Path $Root 'scripts'
}

Initialize-PowerGuardState -Paths $paths

foreach ($source in @($moduleSource, $startupSource, $shutdownSource)) {
    Copy-Item -LiteralPath $source -Destination (Join-Path $paths.Scripts (Split-Path $source -Leaf)) -Force
}

$installedModule = Join-Path $paths.Scripts 'PowerGuard.psm1'
$installedStartup = Join-Path $paths.Scripts 'StartupNotify.ps1'
$installedShutdown = Join-Path $paths.Scripts 'IdleShutdown.ps1'
Import-Module $installedModule -Force

$start = ConvertTo-PowerGuardClockTime -Value $StartTime -Name 'StartTime'
$end = ConvertTo-PowerGuardClockTime -Value $EndTime -Name 'EndTime'
if ($start -eq $end) {
    throw 'StartTime and EndTime must be different.'
}

$config = [ordered]@{
    Version    = 1
    InstalledAt = (Get-Date).ToString('o')
    ComputerName = $env:COMPUTERNAME
    Smtp       = [ordered]@{
        Host = $SmtpHost
        Port = $SmtpPort
        From = $SmtpFrom
    }
    Recipients = @($recipientList)
    Shutdown   = [ordered]@{
        StartTime        = $StartTime
        EndTime          = $EndTime
        IdleMinutes      = $IdleMinutes
        CountdownSeconds = $CountdownSeconds
    }
}
$config | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $paths.Config -Encoding UTF8

$password = $null
if ($InteractiveCredential) {
    $secure = Read-Host -AsSecureString "SMTP password for $SmtpUser"
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        $password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}
elseif (-not [string]::IsNullOrWhiteSpace($CredentialFile)) {
    if (-not (Test-Path -LiteralPath $CredentialFile -PathType Leaf)) {
        throw "Credential file not found: $CredentialFile"
    }
    $password = (Get-Content -LiteralPath $CredentialFile -Raw).Trim()
}
else {
    $secure = Read-Host -AsSecureString "SMTP password for $SmtpUser"
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        $password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}
if ([string]::IsNullOrWhiteSpace($password)) {
    throw 'SMTP password must not be empty.'
}

try {
    $secretInfo = Protect-PowerGuardSecret -Paths $paths -UserName $SmtpUser -Password $password
}
finally {
    $password = $null
}

$credentialCheck = Unprotect-PowerGuardSecret -Paths $paths
if ($credentialCheck.UserName -ne $SmtpUser -or [string]::IsNullOrEmpty($credentialCheck.Password)) {
    throw 'Machine-level DPAPI credential round trip failed.'
}
$credentialCheck.Password = $null

if (-not $SkipEmailTest) {
    Write-Host 'Sending a real SMTP test message...'
    $testBody = Format-PowerGuardTestBody
    [void](Send-PowerGuardMailWithRetry -Paths $paths -Config (Get-PowerGuardConfig -Paths $paths) -Subject ("[TEST] PowerGuard on {0}" -f $env:COMPUTERNAME) -BodyText $testBody -Tag 'install-test' -Attempts 3)
}

$powerShellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $powerShellPath -PathType Leaf)) {
    throw "Windows PowerShell not found: $powerShellPath"
}

$startupArguments = @(
    '-NoLogo'
    '-NoProfile'
    '-NonInteractive'
    '-ExecutionPolicy Bypass'
    '-File'
    ('"{0}"' -f $installedStartup)
    '-Root'
    ('"{0}"' -f $Root)
) -join ' '
$startupAction = New-ScheduledTaskAction -Execute $powerShellPath -Argument $startupArguments
$startupTrigger = New-ScheduledTaskTrigger -AtStartup
$startupTrigger.Delay = 'PT45S'
$startupSettings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
$startupPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest

Register-ScheduledTask `
    -TaskName 'PowerGuard-StartupNotify' `
    -TaskPath '\' `
    -Description 'Email a boot report without requiring a Windows desktop login.' `
    -Action $startupAction `
    -Trigger $startupTrigger `
    -Settings $startupSettings `
    -Principal $startupPrincipal `
    -Force | Out-Null

$duration = if ($end -gt $start) {
    $end - $start
}
else {
    $end.AddDays(1) - $start
}
$shutdownArguments = @(
    '-NoLogo'
    '-NoProfile'
    '-NonInteractive'
    '-ExecutionPolicy Bypass'
    '-WindowStyle'
    'Hidden'
    '-File'
    ('"{0}"' -f $installedShutdown)
    '-Root'
    ('"{0}"' -f $Root)
) -join ' '
$shutdownAction = New-ScheduledTaskAction -Execute $powerShellPath -Argument $shutdownArguments
$shutdownTrigger = New-ScheduledTaskTrigger -Daily -At $StartTime
$shutdownTrigger.Repetition = (New-ScheduledTaskTrigger -Once -At $StartTime `
    -RepetitionInterval (New-TimeSpan -Minutes 5) `
    -RepetitionDuration $duration).Repetition
$shutdownSettings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
$shutdownPrincipal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Highest

Register-ScheduledTask `
    -TaskName 'PowerGuard-IdleShutdown' `
    -TaskPath '\' `
    -Description 'Between the configured hours, prompt and shut down after the configured keyboard and mouse idle time.' `
    -Action $shutdownAction `
    -Trigger $shutdownTrigger `
    -Settings $shutdownSettings `
    -Principal $shutdownPrincipal `
    -Force | Out-Null

$wakeTaskInfo = Register-PowerGuardWakeTask -Root $Root

& "$env:SystemRoot\System32\icacls.exe" $Root /inheritance:r `
    /grant:r 'SYSTEM:(OI)(CI)(F)' 'Administrators:(OI)(CI)(F)' | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "icacls failed while locking down $Root."
}

$legacyTasksRemoved = Remove-PowerGuardLegacyTasks
$startupTask = Get-ScheduledTask -TaskName 'PowerGuard-StartupNotify'
$shutdownTask = Get-ScheduledTask -TaskName 'PowerGuard-IdleShutdown'
[pscustomobject]@{
    Root             = $Root
    Smtp             = '{0}:{1}' -f $SmtpHost, $SmtpPort
    From             = $SmtpFrom
    Recipients       = @($recipientList) -join ', '
    SmtpSecret       = $secretInfo.Path
    StartupTask      = '{0} ({1})' -f $startupTask.TaskName, $startupTask.State
    WakeTask         = '{0} ({1})' -f $wakeTaskInfo.TaskName, $wakeTaskInfo.State
    ShutdownTask     = '{0} ({1})' -f $shutdownTask.TaskName, $shutdownTask.State
    LegacyTasksRemoved = @($legacyTasksRemoved) -join ', '
    ShutdownWindow   = '{0}-{1}' -f $StartTime, $EndTime
    IdleMinutes      = $IdleMinutes
    CountdownSeconds = $CountdownSeconds
    Log              = $paths.Log
} | Format-List
