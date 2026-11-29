[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false

$modulePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'PowerGuard.psm1'
Import-Module $modulePath -Force

$failures = [System.Collections.Generic.List[string]]::new()
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        $script:failures.Add($Message)
    }
}

$paths = Get-PowerGuardPaths
Assert-True ($paths.Root -eq (Join-Path $env:ProgramData 'PowerGuard')) 'Default installation root must be PowerGuard.'
$taskNames = @(Get-PowerGuardTaskNames)
Assert-True ($taskNames.Count -eq 3) 'There must be exactly three current scheduled tasks.'
Assert-True (-not ($taskNames | Where-Object { $_ -notmatch '^PowerGuard-' })) 'Current task names must use the PowerGuard prefix.'
Assert-True (-not (Test-PowerGuardScheduledTask -TaskName 'DefinitelyMissing-PowerGuard-Task')) 'Missing task detection must return false.'
$legacyTaskNames = @(Get-PowerGuardLegacyTaskNames)
Assert-True ($legacyTaskNames.Count -eq 3) 'There must be exactly three legacy task names for migration.'
Assert-True (-not ($legacyTaskNames | Where-Object { $_ -notmatch '^Codex-PowerGuard-' })) 'Legacy task names must stay namespaced for safe migration.'

$secretPath = Join-Path $env:TEMP ('powerguard-secret-{0}' -f [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $secretPath -Force | Out-Null
    $secretPaths = [pscustomobject]@{ Secret = Join-Path $secretPath 'smtp.json' }
    $null = Protect-PowerGuardSecret -Paths $secretPaths -UserName 'sender@example.invalid' -Password 'round-trip-value'
    $roundTrip = Unprotect-PowerGuardSecret -Paths $secretPaths
    Assert-True ($roundTrip.UserName -eq 'sender@example.invalid' -and $roundTrip.Password -eq 'round-trip-value') 'SMTP secret must round-trip through machine DPAPI.'
    $roundTrip.Password = $null
}
finally {
    if (Test-Path -LiteralPath $secretPath) {
        Remove-Item -LiteralPath $secretPath -Recurse -Force
    }
}

$mime = Format-PowerGuardMimeMessage `
    -From 'sender@example.invalid' `
    -To 'recipient@example.invalid' `
    -Subject 'PowerGuard 中文主题' `
    -BodyText 'PowerGuard 中文正文' `
    -MessageId '<test@example.invalid>' `
    -Tag 'unit-test'

Assert-True ($mime.StartsWith('From: sender@example.invalid')) 'MIME must start with the From header.'
Assert-True ($mime -match "`r`nContent-Type: text/plain; charset=UTF-8`r`n") 'MIME must declare UTF-8 text/plain.'
Assert-True ($mime -match "`r`nContent-Transfer-Encoding: base64`r`n") 'MIME must describe body transfer encoding.'
Assert-True ($mime -notmatch "`r`n`r`nRnJvbTog") 'MIME must not contain an already encoded message.'

$headerEnd = $mime.IndexOf("`r`n`r`n", [StringComparison]::Ordinal)
$encodedBody = $mime.Substring($headerEnd + 4).Replace("`r`n", '')
$decodedBody = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encodedBody))
Assert-True ($decodedBody -ceq 'PowerGuard 中文正文') 'Body must decode to the original Unicode text.'

$subjectMatch = [regex]::Match($mime, 'Subject: =\?UTF-8\?B\?([^?]+)\?=')
Assert-True $subjectMatch.Success 'Subject must use UTF-8 encoded-word syntax.'
if ($subjectMatch.Success) {
    $decodedSubject = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($subjectMatch.Groups[1].Value))
    Assert-True ($decodedSubject -ceq 'PowerGuard 中文主题') 'Subject must decode to the original Unicode text.'
}

$invalidConfigPath = Join-Path $env:TEMP ('powerguard-test-{0}' -f [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $invalidConfigPath -Force | Out-Null
    $paths = [pscustomobject]@{
        Root         = $invalidConfigPath
        Config       = Join-Path $invalidConfigPath 'config.json'
        Secret       = Join-Path $invalidConfigPath 'secrets\smtp.json'
        RuntimeState = Join-Path $invalidConfigPath 'state\boot-record.json'
        Log          = Join-Path $invalidConfigPath 'logs\powerguard.log'
        Scripts      = Join-Path $invalidConfigPath 'scripts'
    }
    @{
        Smtp       = @{ Host = 'smtp.163.com'; Port = 465; From = 'sender@example.invalid' }
        Recipients = @('recipient@example.invalid')
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $paths.Config -Encoding UTF8
    $threw = $false
    try {
        $null = Get-PowerGuardConfig -Paths $paths
    }
    catch {
        $threw = $true
    }
    Assert-True $threw 'Config validation must reject a missing Shutdown section.'
}
finally {
    if (Test-Path -LiteralPath $invalidConfigPath) {
        Remove-Item -LiteralPath $invalidConfigPath -Recurse -Force
    }
}

$startupXmlPath = Join-Path $PSScriptRoot 'fixtures\startup-task.xml'
$wakeXmlPath = Join-Path $PSScriptRoot 'fixtures\wake-task.xml'
$shutdownXmlPath = Join-Path $PSScriptRoot 'fixtures\idle-task.xml'
$startupXml = Get-Content -LiteralPath $startupXmlPath -Raw
$wakeXml = Get-Content -LiteralPath $wakeXmlPath -Raw
$shutdownXml = Get-Content -LiteralPath $shutdownXmlPath -Raw
Assert-True ($startupXml -match '<UserId>S-1-5-18</UserId>' -and $startupXml -match '<BootTrigger>') 'Startup task must run as SYSTEM with a boot trigger.'
Assert-True ($wakeXml -match '<EventTrigger>' -and $wakeXml -match 'Power-Troubleshooter') 'Wake task must use the Power-Troubleshooter event.'
Assert-True ($shutdownXml -match '<LogonType>InteractiveToken</LogonType>' -and $shutdownXml -match '<CalendarTrigger>') 'Idle task must run interactively on a daily trigger.'

if ($failures.Count -gt 0) {
    $failures | ForEach-Object { Write-Error $_ }
    exit 1
}

Write-Host "PASS: $($failures.Count) failures across MIME and task checks." -ForegroundColor Green
