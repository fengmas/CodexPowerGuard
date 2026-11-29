[CmdletBinding()]
param(
    [string]$Root = (Join-Path $env:ProgramData 'CodexPowerGuard')
)

$ErrorActionPreference = 'Stop'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Start an elevated PowerShell window, then run Configure.ps1 again.'
}

Write-Host 'CodexPowerGuard configuration' -ForegroundColor Cyan
Write-Host 'Press Enter to accept the value shown in brackets.' -ForegroundColor DarkGray
$smtpUser = Read-Host 'SMTP account, for example name@example.com'
if ([string]::IsNullOrWhiteSpace($smtpUser)) {
    throw 'SMTP account is required.'
}

$recipient = Read-Host "Notification recipient [$smtpUser]"
if ([string]::IsNullOrWhiteSpace($recipient)) {
    $recipient = $smtpUser
}

$smtpHost = Read-Host 'SMTP host for TLS port 465 [smtp.163.com]'
if ([string]::IsNullOrWhiteSpace($smtpHost)) {
    $smtpHost = 'smtp.163.com'
}
$startTime = Read-Host 'Shutdown check start time [02:00]'
if ([string]::IsNullOrWhiteSpace($startTime)) {
    $startTime = '02:00'
}
$endTime = Read-Host 'Shutdown check end time [07:00]'
if ([string]::IsNullOrWhiteSpace($endTime)) {
    $endTime = '07:00'
}

$credentialFile = Join-Path $env:TEMP ('codex-powerguard-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
try {
    $secure = Read-Host -AsSecureString 'SMTP password or authorization code'
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        if ([string]::IsNullOrWhiteSpace($plain)) {
            throw 'SMTP password must not be empty.'
        }
        [IO.File]::WriteAllText($credentialFile, $plain, [Text.UTF8Encoding]::new($false))
        $plain = $null
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }

    Import-Module (Join-Path $PSScriptRoot 'PowerGuard.psm1') -Force
    Install-PowerGuard `
        -Root $Root `
        -SmtpHost $smtpHost `
        -SmtpPort 465 `
        -SmtpUser $smtpUser `
        -SmtpFrom $smtpUser `
        -Recipients @($recipient) `
        -CredentialFile $credentialFile `
        -StartTime $startTime `
        -EndTime $endTime | Format-List
}
finally {
    if (Test-Path -LiteralPath $credentialFile) {
        Clear-Content -LiteralPath $credentialFile -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $credentialFile -Force -ErrorAction SilentlyContinue
    }
}
